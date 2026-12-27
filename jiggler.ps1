Add-Type @"
using System;
using System.Runtime.InteropServices;
public class HumanMouse {
    [StructLayout(LayoutKind.Sequential)]
    public struct POINT { public int X; public int Y; }

    [DllImport("user32.dll")] public static extern bool GetCursorPos(out POINT lpPoint);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] public static extern int GetSystemMetrics(int nIndex);
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, UIntPtr dwExtraInfo);
    [DllImport("kernel32.dll", SetLastError = true)] public static extern uint SetThreadExecutionState(uint esFlags);
}
"@

$MOUSEEVENTF_MOVE = 0x0001

# Decimal uint32 flags (fixes PowerShell 0x80000000 negative int error)
[uint32]$ES_CONTINUOUS       = 2147483648
[uint32]$ES_SYSTEM_REQUIRED  = 1
[uint32]$ES_DISPLAY_REQUIRED = 2

$SW = [HumanMouse]::GetSystemMetrics(0)
$SH = [HumanMouse]::GetSystemMetrics(1)

$isRDP = ($env:SESSIONNAME -like "RDP*")
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)

$marginX = [int]($SW * 0.05)
$marginY = [int]($SH * 0.05)
$LEFT = $marginX; $RIGHT = $SW - $marginX; $TOP = $marginY; $BOTTOM = $SH - $marginY

# Target region slightly inside the margin so targets never trigger "near edge"
$TLEFT = $LEFT + 30; $TRIGHT = $RIGHT - 30; $TTOP = $TOP + 30; $TBOTTOM = $BOTTOM - 30

function ClampX([double]$v) { return [Math]::Max($LEFT, [Math]::Min($RIGHT, $v)) }
function ClampY([double]$v) { return [Math]::Max($TOP, [Math]::Min($BOTTOM, $v)) }
function ClampScreenX([double]$v) { return [Math]::Max(0, [Math]::Min($SW - 1, $v)) }
function ClampScreenY([double]$v) { return [Math]::Max(0, [Math]::Min($SH - 1, $v)) }

function Get-CursorPos {
    $p = New-Object HumanMouse+POINT
    [HumanMouse]::GetCursorPos([ref]$p) | Out-Null
    return $p
}

function Keep-Awake {
    [HumanMouse]::SetThreadExecutionState($ES_CONTINUOUS -bor $ES_SYSTEM_REQUIRED -bor $ES_DISPLAY_REQUIRED) | Out-Null
}

function Send-IdlePing {
    [HumanMouse]::mouse_event($MOUSEEVENTF_MOVE, 0, 0, 0, [UIntPtr]::Zero)
}

# Absolute move: works reliably over RDP and over Word/Office I-beam/capture,
# then sends a 0,0 input event so Windows resets the idle timer.
function Move-Absolute([int]$x, [int]$y) {
    [HumanMouse]::SetCursorPos($x, $y) | Out-Null
    [HumanMouse]::mouse_event($MOUSEEVENTF_MOVE, 0, 0, 0, [UIntPtr]::Zero)
}

function Get-Distance([double]$x1, [double]$y1, [double]$x2, [double]$y2) {
    return [Math]::Sqrt([Math]::Pow($x2 - $x1, 2) + [Math]::Pow($y2 - $y1, 2))
}

function Add-RecentTarget($pt) {
    [void]$recentTargets.Add($pt)
    if ($recentTargets.Count -gt 8) { $recentTargets.RemoveAt(0) }
}

function Get-RandomTarget {
    param([double]$curX, [double]$curY, [double]$minDist, [double]$minSep)
    $best = $null
    $bestScore = -1
    for ($attempt = 0; $attempt -lt 150; $attempt++) {
        $x = Get-Random -Minimum ([int]$TLEFT) -Maximum ([int]$TRIGHT)
        $y = Get-Random -Minimum ([int]$TTOP)  -Maximum ([int]$TBOTTOM)
        $dCur = Get-Distance $curX $curY $x $y
        if ($dCur -lt $minDist) { continue }
        $ok = $true
        foreach ($pt in $recentTargets) {
            if ((Get-Distance $pt.X $pt.Y $x $y) -lt $minSep) { $ok = $false; break }
        }
        if ($ok) { return [PSCustomObject]@{ X = $x; Y = $y } }
        $score = $dCur
        foreach ($pt in $recentTargets) {
            $dd = Get-Distance $pt.X $pt.Y $x $y
            if ($dd -lt $score) { $score = $dd }
        }
        if ($score -gt $bestScore) {
            $bestScore = $score
            $best = [PSCustomObject]@{ X = $x; Y = $y }
        }
    }
    if ($best) { return $best }
    return [PSCustomObject]@{
        X = Get-Random -Minimum ([int]$TLEFT) -Maximum ([int]$TRIGHT)
        Y = Get-Random -Minimum ([int]$TTOP)  -Maximum ([int]$TBOTTOM)
    }
}

function Move-BezierHuman {
    param([double]$StartX, [double]$StartY, [double]$EndX, [double]$EndY)

    $StartX = ClampScreenX $StartX; $StartY = ClampScreenY $StartY
    $EndX   = ClampX $EndX;         $EndY   = ClampY $EndY

    $dist = Get-Distance $StartX $StartY $EndX $EndY
    if ($dist -lt 10) { return $false }

    $midX = ($StartX + $EndX) / 2.0
    $midY = ($StartY + $EndY) / 2.0
    $curve = [Math]::Min($dist * 0.35, 220) * (0.3 + (Get-Random -Minimum 0 -Maximum 70) / 100.0)
    $angle = Get-Random -Minimum 0 -Maximum 360
    $rad = $angle * [Math]::PI / 180.0
    $ctrlX = ClampX ($midX + [Math]::Cos($rad) * $curve)
    $ctrlY = ClampY ($midY + [Math]::Sin($rad) * $curve)

    $durationMs = 350 + ($dist * 0.55) + (Get-Random -Minimum 0 -Maximum 500)
    if ($durationMs -gt 3000) { $durationMs = 3000 }
    $steps = [int]($durationMs / 12)
    if ($steps -lt 25) { $steps = 25 }

    $paused = $false
    $pauseAt = Get-Random -Minimum ([int]($steps * 0.3)) -Maximum ([int]($steps * 0.7))

    for ($i = 1; $i -le $steps; $i++) {
        $t = $i / $steps
        $e = $t * $t * (3 - 2 * $t)

        $x = [Math]::Pow(1 - $e, 2) * $StartX + 2 * (1 - $e) * $e * $ctrlX + [Math]::Pow($e, 2) * $EndX
        $y = [Math]::Pow(1 - $e, 2) * $StartY + 2 * (1 - $e) * $e * $ctrlY + [Math]::Pow($e, 2) * $EndY

        $x = $x + (Get-Random -Minimum -1 -Maximum 2)
        $y = $y + (Get-Random -Minimum -1 -Maximum 2)

        $px = [int](ClampScreenX $x)
        $py = [int](ClampScreenY $y)

        Move-Absolute $px $py

        # Only check for user grabbing mouse on local console, not RDP
        if (-not $isRDP) {
            $now = Get-CursorPos
            if ([Math]::Abs($now.X - $px) -gt 80 -or [Math]::Abs($now.Y - $py) -gt 80) {
                return $false
            }
        }

        if (-not $paused -and $i -ge $pauseAt -and (Get-Random -Minimum 0 -Maximum 100) -lt 8) {
            Start-Sleep -Milliseconds (Get-Random -Minimum 80 -Maximum 250)
            $paused = $true
        }

        Start-Sleep -Milliseconds (Get-Random -Minimum 7 -Maximum 16)
    }
    return $true
}

function Test-NearEdge {
    param($p)
    return ($p.X -le ($LEFT + 10)) -or ($p.X -ge ($RIGHT - 10)) -or
           ($p.Y -le ($TOP + 10))  -or ($p.Y -ge ($BOTTOM - 10))
}

Keep-Awake

Write-Host ("Full-screen random jiggler running. RDP={0}, Admin={1}, Screen={2}x{3}" -f $isRDP, $isAdmin, $SW, $SH) -ForegroundColor Green
Write-Host "~15s glide to a new random spot, no repeats. Ctrl+C to stop." -ForegroundColor Green

$recentTargets = New-Object System.Collections.ArrayList
$diag = [Math]::Sqrt([Math]::Pow($SW, 2) + [Math]::Pow($SH, 2))
$minTravel = [Math]::Max(180, $diag * 0.22)
$minSep = [Math]::Max(120, $diag * 0.10)

while ($true) {
    $waitSec = 15 + (Get-Random -Minimum -3 -Maximum 4)
    $elapsed = 0
    while ($elapsed -lt $waitSec) {
        $chunk = Get-Random -Minimum 4 -Maximum 7
        if (($elapsed + $chunk) -gt $waitSec) { $chunk = $waitSec - $elapsed }
        Start-Sleep -Seconds $chunk
        $elapsed += $chunk
        Send-IdlePing
        Keep-Awake
    }

    $cur = Get-CursorPos

    if (Test-NearEdge $cur) {
        $inX = Get-Random -Minimum ([int]($SW * 0.20)) -Maximum ([int]($SW * 0.80))
        $inY = Get-Random -Minimum ([int]($SH * 0.20)) -Maximum ([int]($SH * 0.80))
        if (Move-BezierHuman -StartX $cur.X -StartY $cur.Y -EndX $inX -EndY $inY) {
            Add-RecentTarget ([PSCustomObject]@{ X = $inX; Y = $inY })
        }
        $cur = Get-CursorPos
    }

    $target = Get-RandomTarget -curX $cur.X -curY $cur.Y -minDist $minTravel -minSep $minSep
    if (Move-BezierHuman -StartX $cur.X -StartY $cur.Y -EndX $target.X -EndY $target.Y) {
        Add-RecentTarget $target
    }
}