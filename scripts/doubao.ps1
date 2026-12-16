#requires -version 7.0
<#
  doubao.ps1 —— 用命令行驱动「豆包工作版」桌面客户端

  用法示例：
    .\doubao.ps1 send "帮我把这份需求整理成大纲，并写到 docs 目录"
    .\doubao.ps1 send -File .\command.txt
    .\doubao.ps1 fill "只填进输入框，我自己回车"
    .\doubao.ps1 start
    .\doubao.ps1 status
    .\doubao.ps1 shot -SaveTo .\now.png
    .\doubao.ps1 clear

  说明：
    - 默认先清空输入框再粘贴；清空前会把输入框原有内容备份到临时目录并打印路径。
    - -NoClear 保留已有内容，追加粘贴。
    - fill 只填不发，方便人工确认后再回车。
    - 被其他程序调用时加 -Quiet，只关心退出码（成功 0，失败 1）。
#>
[CmdletBinding()]
param(
    [Parameter(Position = 0)]
    [ValidateSet('ask', 'send', 'fill', 'start', 'status', 'shot', 'clear', 'wait', 'new', 'help')]
    [string]$Action = 'status',

    [Parameter(Position = 1)]
    [string]$Text,

    [string]$File,
    [string]$Title,
    [string]$SaveTo,
    [int]$Wait = 0,
    [switch]$Json,
    [switch]$NoClear,
    [switch]$ByButton,
    [switch]$Quiet
)

$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
# 被其他程序以管道调用时保持 UTF-8 输出（否则中文会被系统代码页编码成乱码）
try { $OutputEncoding = [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---------------------------------------------------------------- Win32 封装
Add-Type -AssemblyName System.Drawing
Add-Type @"
using System;
using System.Runtime.InteropServices;
public static class DoubaoWin {
    [DllImport("user32.dll")] public static extern bool SetProcessDpiAwarenessContext(IntPtr c);
    [DllImport("user32.dll")] public static extern bool GetWindowRect(IntPtr h, out RECT r);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr h);
    [DllImport("user32.dll")] public static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr h, int c);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr h);
    [DllImport("user32.dll")] public static extern uint GetWindowThreadProcessId(IntPtr h, IntPtr p);
    [DllImport("user32.dll")] public static extern bool AttachThreadInput(uint a, uint b, bool f);
    [DllImport("kernel32.dll")] public static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int x, int y);
    public delegate bool EnumProc(IntPtr h, IntPtr l);
    [DllImport("user32.dll")] public static extern bool EnumWindows(EnumProc cb, IntPtr p);
    [DllImport("user32.dll")] public static extern bool IsWindowVisible(IntPtr h);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] public static extern int GetWindowTextW(IntPtr h, System.Text.StringBuilder s, int n);
    public static System.Collections.Generic.List<IntPtr> FindBig() {
        var found = new System.Collections.Generic.List<IntPtr>();
        EnumWindows((h, l) => {
            if (!IsWindowVisible(h)) return true;
            RECT r;
            if (!GetWindowRect(h, out r)) return true;
            int w = r.Right - r.Left; int hh = r.Bottom - r.Top;
            if (w < 800 || hh < 600) return true;
            var sb = new System.Text.StringBuilder(256);
            GetWindowTextW(h, sb, 256);
            if (sb.ToString().Contains("豆包")) found.Add(h);
            return true;
        }, IntPtr.Zero);
        return found;
    }
    [DllImport("user32.dll")] public static extern void mouse_event(uint f, uint dx, uint dy, uint d, IntPtr e);
    [DllImport("user32.dll")] public static extern void keybd_event(byte vk, byte scan, uint flags, IntPtr e);
    [StructLayout(LayoutKind.Sequential)] public struct RECT { public int Left, Top, Right, Bottom; }
}
"@ -ErrorAction SilentlyContinue

[void][DoubaoWin]::SetProcessDpiAwarenessContext([IntPtr](-4))

$VK_CTRL = 0x11; $VK_V = 0x56; $VK_A = 0x41; $VK_C = 0x43; $VK_ENTER = 0x0D; $VK_DEL = 0x2E
$StateDir = Join-Path $env:TEMP 'doubao-cli'
# 豆包可执行文件位置：优先环境变量 DOUBAO_EXE，再按常见安装位置查找
$AppPaths = @(
    $env:DOUBAO_EXE,
    'F:\Doubao\app\Doubao.exe',
    'F:\Doubao\Doubao.exe',
    (Join-Path $env:LOCALAPPDATA 'Doubao\app\Doubao.exe'),
    (Join-Path $env:LOCALAPPDATA 'Doubao\Doubao.exe'),
    (Join-Path $env:LOCALAPPDATA 'Programs\Doubao\Doubao.exe'),
    'C:\Program Files\Doubao\Doubao.exe',
    'C:\Program Files (x86)\Doubao\Doubao.exe'
) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) }

function Say($msg) { if (-not $Quiet) { Write-Output $msg } }

# ---------------------------------------------------------------- 窗口
function Get-DoubaoWindow {
    # Electron 多进程：.NET 的 MainWindowHandle 指向的是隐藏小窗，
    # 真主窗口得用 EnumWindows 照尺寸+标题找（DoubaoWin.FindBig）。
    $hwnds = @()
    try { $hwnds = [DoubaoWin]::FindBig() } catch { }
    if ($hwnds.Count -gt 0) {
        $best = $hwnds[0]
        foreach ($h in $hwnds) {
            $rr = Get-WindowRect $h
            $rb = Get-WindowRect $best
            if (($rr.Right - $rr.Left) * ($rr.Bottom - $rr.Top) -gt ($rb.Right - $rb.Left) * ($rb.Bottom - $rb.Top)) { $best = $h }
        }
        return [PSCustomObject]@{ Id = 0; MainWindowHandle = $best; MainWindowTitle = '豆包' }
    }
    # 兜底：旧逻辑
    $cands = Get-Process Doubao -ErrorAction SilentlyContinue |
        Where-Object { $_.MainWindowHandle -ne 0 } |
        ForEach-Object {
            try {
                $r = Get-WindowRect $_.MainWindowHandle
                $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
                if ($w -gt 800 -and $h -gt 600) { [PSCustomObject]@{ Proc = $_; Area = $w * $h } }
            } catch { }
        } |
        Sort-Object Area -Descending
    if ($cands) { return ($cands | Select-Object -First 1).Proc }
    return $null
}

function Get-WindowRect($hwnd) {
    $r = New-Object DoubaoWin+RECT
    [void][DoubaoWin]::GetWindowRect($hwnd, [ref]$r)
    return $r
}

function Set-Foreground($hwnd) {
    if ([DoubaoWin]::IsIconic($hwnd)) {
        [void][DoubaoWin]::ShowWindow($hwnd, 9)
        Start-Sleep -Milliseconds 600
    }
    $fg = [DoubaoWin]::GetForegroundWindow()
    if ($fg -eq $hwnd) { return $true }
    $fgThread = [DoubaoWin]::GetWindowThreadProcessId($fg, [IntPtr]::Zero)
    $myThread = [DoubaoWin]::GetCurrentThreadId()
    [void][DoubaoWin]::AttachThreadInput($myThread, $fgThread, $true)
    [void][DoubaoWin]::SetForegroundWindow($hwnd)
    [void][DoubaoWin]::AttachThreadInput($myThread, $fgThread, $false)
    Start-Sleep -Milliseconds 350
    return ([DoubaoWin]::GetForegroundWindow() -eq $hwnd)
}

function Get-InputPoint($hwnd) {
    $r = Get-WindowRect $hwnd
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    # Y 用"距底边固定像素"，不随窗口高度缩放；X 用比例（输入框会跟着宽度伸缩）
    $y = $r.Bottom - 130
    return @{ X = $r.Left + [int]($w * 0.46); Y = $y }
}

function Get-SendButtonPoint($hwnd) {
    $r = Get-WindowRect $hwnd
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    return @{ X = $r.Left + [int]($w * 0.909); Y = $r.Top + [int]($h * 0.937) }
}

# ---------------------------------------------------------------- 输入模拟
function Invoke-Click([int]$x, [int]$y) {
    [void][DoubaoWin]::SetCursorPos($x, $y)
    Start-Sleep -Milliseconds 90
    [DoubaoWin]::mouse_event(0x0002, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 50
    [DoubaoWin]::mouse_event(0x0004, 0, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 120
}

function Send-Key([int]$vk) {
    [DoubaoWin]::keybd_event([byte]$vk, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    [DoubaoWin]::keybd_event([byte]$vk, 0, 2, [IntPtr]::Zero)
}

function Send-Combo([int]$mod, [int]$vk) {
    [DoubaoWin]::keybd_event([byte]$mod, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    [DoubaoWin]::keybd_event([byte]$vk, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    [DoubaoWin]::keybd_event([byte]$vk, 0, 2, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 40
    [DoubaoWin]::keybd_event([byte]$mod, 0, 2, [IntPtr]::Zero)
}

function Set-ClipboardText([string]$value) {
    for ($i = 0; $i -lt 6; $i++) {
        try { Set-Clipboard -Value $value; return $true }
        catch { Start-Sleep -Milliseconds 150 }
    }
    return $false
}

function Paste-Text([string]$value) {
    if (-not (Set-ClipboardText $value)) { throw '剪贴板被占用，写入失败' }
    Start-Sleep -Milliseconds 150
    Send-Combo $VK_CTRL $VK_V
    Start-Sleep -Milliseconds 600
}

# 读取输入框当前内容（Ctrl+A / Ctrl+C，只读，不会触发发送）
function Get-ComposerText {
    $sentinel = '<<db-tool-empty-' + (Get-Random) + '>>'
    if (-not (Set-ClipboardText $sentinel)) { return $null }
    Send-Combo $VK_CTRL $VK_A
    Start-Sleep -Milliseconds 200
    Send-Combo $VK_CTRL $VK_C
    Start-Sleep -Milliseconds 500
    $t = $null
    try { $t = Get-Clipboard -Raw } catch { }
    if ($null -eq $t -or $t -eq $sentinel -or $t.Trim() -eq '') { return $null }
    return $t
}

function Save-DraftBackup([string]$content) {
    New-Item -ItemType Directory -Path $StateDir -Force | Out-Null
    $bf = Join-Path $StateDir ("overtaken-{0}.txt" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    Set-Content -LiteralPath $bf -Value $content -Encoding UTF8
    return $bf
}

# ---------------------------------------------------------------- 状态 / 启动
function Invoke-Status {
    $p = Get-DoubaoWindow
    if (-not $p) {
        Say '豆包：未运行（未找到窗口）'
        return
    }
    $r = Get-WindowRect $p.MainWindowHandle
    Say ("豆包：运行中  PID={0}  窗口标题={1}" -f $p.Id, $p.MainWindowTitle)
    Say ("窗口位置：{0},{1}  尺寸：{2}x{3}" -f $r.Left, $r.Top, ($r.Right - $r.Left), ($r.Bottom - $r.Top))
}

function Invoke-NewChat {
    $p = Get-DoubaoWindow
    if (-not $p) { throw '豆包未运行，先执行: doubao.ps1 start' }
    $hwnd = $p.MainWindowHandle
    [void](Set-Foreground $hwnd)
    Start-Sleep -Milliseconds 600

    # 主路：豆包真实快捷键 Ctrl+Shift+K（比点坐标稳）
    $VK_CTRL = 0x11; $VK_SHIFT = 0x10; $VK_K = 0x4B
    $VK_CTRL, $VK_SHIFT, $VK_K | ForEach-Object { }
    [DoubaoWin]::keybd_event($VK_CTRL, 0, 0, [IntPtr]::Zero)
    [DoubaoWin]::keybd_event($VK_SHIFT, 0, 0, [IntPtr]::Zero)
    [DoubaoWin]::keybd_event($VK_K, 0, 0, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 80
    [DoubaoWin]::keybd_event($VK_K, 0, 2, [IntPtr]::Zero)
    [DoubaoWin]::keybd_event($VK_SHIFT, 0, 2, [IntPtr]::Zero)
    [DoubaoWin]::keybd_event($VK_CTRL, 0, 2, [IntPtr]::Zero)
    Start-Sleep -Milliseconds 1800

    # 验证：标题应该变成新对话（或者变得很短）
    $sb = New-Object System.Text.StringBuilder 512
    [void][DoubaoWin]::GetWindowTextW($hwnd, $sb, 512)
    $title = $sb.ToString()
    if ($title -match '新对话' -or $title.Length -le 8) {
        Say '已新建对话'
        return
    }

    # 兜底：点侧边栏
    $r = Get-WindowRect $hwnd
    Invoke-Click ($r.Left + 81) ($r.Top + 197)
    Start-Sleep -Milliseconds 1500
    Say '已新建对话（点击兜底）'
}

function Invoke-Start {
    $p = Get-DoubaoWindow
    if ($p) {
        [void](Set-Foreground $p.MainWindowHandle)
        Say '豆包已在运行，已切到前台'
        return
    }
    $exe = $AppPaths | Where-Object { Test-Path -LiteralPath $_ } | Select-Object -First 1
    if (-not $exe) { throw "未找到 Doubao.exe（已尝试 $($AppPaths -join '、')）" }
    Start-Process -FilePath $exe | Out-Null
    for ($i = 0; $i -lt 40; $i++) {
        Start-Sleep -Milliseconds 500
        $p = Get-DoubaoWindow
        if ($p) { break }
    }
    if (-not $p) { throw '豆包启动超时（20 秒内未出现窗口）' }
    [void](Set-Foreground $p.MainWindowHandle)
    Say '豆包已启动'
}

function Get-SourceText {
    if ($File) {
        $path = Resolve-Path -LiteralPath $File -ErrorAction Stop
        $raw = Get-Content -LiteralPath $path -Raw -Encoding UTF8
        return $raw.TrimEnd()
    }
    if ([string]::IsNullOrWhiteSpace($Text)) { throw '没有内容：请传入文本参数或 -File 路径' }
    return $Text
}

# ---------------------------------------------------------------- 核心：填入 / 发送
function Invoke-TypeIntoComposer([string]$content, [switch]$doSend) {
    $p = Get-DoubaoWindow
    if (-not $p) { throw '豆包未运行，先执行: doubao.ps1 start' }
    $hwnd = $p.MainWindowHandle

    if (-not (Set-Foreground $hwnd)) {
        Say '警告：窗口未能切到前台，仍继续尝试输入（可能失败）'
    }

    $pt = Get-InputPoint $hwnd
    Invoke-Click $pt.X $pt.Y
    Start-Sleep -Milliseconds 250

    $origClip = $null
    try { $origClip = Get-Clipboard -Raw } catch { }

    if (-not $NoClear) {
        $draft = Get-ComposerText
        if ($draft) {
            $bf = Save-DraftBackup $draft
            Say "输入框原有内容已备份：$bf"
        }
        Send-Combo $VK_CTRL $VK_A
        Start-Sleep -Milliseconds 150
        Send-Key $VK_DEL
        Start-Sleep -Milliseconds 150
    }

    Paste-Text $content
    Start-Sleep -Milliseconds 300

    if ($null -ne $origClip -and $origClip -ne '') {
        try { Set-ClipboardText $origClip | Out-Null } catch { }
    }

    if ($doSend) {
        if ($ByButton) {
            $sb = Get-SendButtonPoint $hwnd
            Invoke-Click $sb.X $sb.Y
        }
        else {
            Send-Key $VK_ENTER
        }
        Start-Sleep -Milliseconds 400
        Say ("已发送（{0} 字符）" -f $content.Length)
        if ($Wait -gt 0) { Invoke-WaitReply $hwnd $Wait 25 45 }
    }
    else {
        Say ("已填入输入框，未发送（{0} 字符）。回车或点右下角按钮即可发出。" -f $content.Length)
    }
}

# ---------------------------------------------------------------- 清空输入框
function Invoke-Clear {
    $p = Get-DoubaoWindow
    if (-not $p) { throw '豆包未运行' }
    $hwnd = $p.MainWindowHandle
    [void](Set-Foreground $hwnd)
    $pt = Get-InputPoint $hwnd
    Invoke-Click $pt.X $pt.Y
    Start-Sleep -Milliseconds 200

    $draft = Get-ComposerText
    if (-not $draft) { Say '输入框本来就是空的'; return }
    $bf = Save-DraftBackup $draft
    Send-Combo $VK_CTRL $VK_A
    Start-Sleep -Milliseconds 150
    Send-Key $VK_DEL
    Start-Sleep -Milliseconds 200
    Say "已清空输入框；原内容备份：$bf"
}

function Save-WindowImage($hwnd, [string]$path) {
    $r = Get-WindowRect $hwnd
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    $bmp = New-Object System.Drawing.Bitmap $w, $h
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($r.Left, $r.Top, 0, 0, (New-Object System.Drawing.Size $w, $h))
    $path = [System.IO.Path]::GetFullPath($path)
    $bmp.Save($path, [System.Drawing.Imaging.ImageFormat]::Png)
    $g.Dispose(); $bmp.Dispose()
    return $path
}

# ---------------------------------------------------------------- 截图
function Invoke-Shot {
    $p = Get-DoubaoWindow
    if (-not $p) { throw '豆包未运行' }
    $hwnd = $p.MainWindowHandle
    [void](Set-Foreground $hwnd)
    Start-Sleep -Milliseconds 300
    if (-not $SaveTo) {
        $SaveTo = Join-Path $env:TEMP ("doubao-shot-{0}.png" -f (Get-Date -Format 'yyyyMMdd-HHmmss'))
    }
    $path = Save-WindowImage $hwnd $SaveTo
    Say "截图已保存：$path"
}

# ---------------------------------------------------------------- 等待回复
# 取一块屏幕区域缩略后的指纹，用于判断画面是否还在变化
function Get-RegionFingerprint([int]$x, [int]$y, [int]$w, [int]$h) {
    $bmp = New-Object System.Drawing.Bitmap $w, $h
    $g = [System.Drawing.Graphics]::FromImage($bmp)
    $g.CopyFromScreen($x, $y, 0, 0, (New-Object System.Drawing.Size $w, $h))
    $g.Dispose()
    $small = New-Object System.Drawing.Bitmap 40, 24
    $g2 = [System.Drawing.Graphics]::FromImage($small)
    $g2.DrawImage($bmp, 0, 0, 40, 24)
    $g2.Dispose(); $bmp.Dispose()
    $sb = New-Object System.Text.StringBuilder
    for ($i = 0; $i -lt 40; $i += 2) {
        for ($j = 0; $j -lt 24; $j += 2) {
            $c = $small.GetPixel($i, $j)
            [void]$sb.Append([int]($c.R / 16)).Append([int]($c.G / 16)).Append([int]($c.B / 16))
        }
    }
    $small.Dispose()
    return $sb.ToString()
}

function Invoke-WaitReply($hwnd, [int]$maxSeconds, [int]$quietSamples = 13, [int]$idleAfter = 20) {
    [void](Set-Foreground $hwnd)
    Start-Sleep -Milliseconds 300

    $r = Get-WindowRect $hwnd
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    $rx = $r.Left + [int]($w * 0.22)
    $ry = $r.Top + [int]($h * 0.07)
    $rw = [int]($w * 0.76)
    $rh = [int]($h * 0.78)

    $t0 = Get-Date
    $deadline = $t0.AddSeconds($maxSeconds)
    $prev = $null
    $stable = 0
    $started = $false
    $nextNote = 10
    $notFocused = 0

    Say ("等待回复中（最长 {0} 秒，约 {1} 秒无变化判定结束）…" -f $maxSeconds, [int]($quietSamples * 0.6))

    while ((Get-Date) -lt $deadline) {
        Start-Sleep -Milliseconds 600

        # 窗口不在前台时截到的是别的画面，跳过本帧
        if ([DoubaoWin]::GetForegroundWindow() -ne $hwnd) {
            $notFocused++
            continue
        }
        $notFocused = 0

        $fp = Get-RegionFingerprint $rx $ry $rw $rh
        $elapsed = [int]((Get-Date) - $t0).TotalSeconds

        if ($null -eq $prev) { $prev = $fp; continue }

        if ($fp -ne $prev) {
            $prev = $fp
            $stable = 0
            if (-not $started) { $started = $true; Say ("[{0}s] 检测到开始输出…" -f $elapsed) }
        }
        else {
            $stable++
            if (-not $started -and $elapsed -ge $idleAfter) {
                Say ("[{0}s] 画面一直没变化：可能本轮还没开始输出，也可能在后台跑工具（无法区分）" -f $elapsed)
                return
            }
            if ($started -and $stable -ge $quietSamples) {
                Say ("[{0}s] 回复已停止变化，判定结束" -f $elapsed)
                return
            }
        }

        if ($elapsed -ge $nextNote) {
            Say ("[{0}s] 仍在生成…" -f $elapsed)
            $nextNote += 10
        }
    }

    if ($notFocused -gt 0) { Say '提示：等待期间窗口不在前台，可能漏判' }
    Say ("等待超时（{0} 秒），回复可能仍在生成，用 doubao.ps1 shot 看当前画面" -f $maxSeconds)
    $script:WaitTimedOut = $true
}

# ---------------------------------------------------------------- 取回复文本
# 复制当前会话「已经渲染出来」的文字（全选只影响可见区域，不会串到别的会话）
function Get-ChatText($hwnd) {
    $orig = $null
    try { $orig = Get-Clipboard -Raw } catch { }
    $sentinel = '<<db-copy-sentinel-' + (Get-Random) + '>>'

    $r = Get-WindowRect $hwnd
    $w = $r.Right - $r.Left; $h = $r.Bottom - $r.Top
    Invoke-Click ($r.Left + [int]($w * 0.46)) ($r.Top + [int]($h * 0.30))
    Start-Sleep -Milliseconds 250

    if (-not (Set-ClipboardText $sentinel)) { throw '剪贴板被占用，无法复制会话文本' }
    Send-Combo $VK_CTRL $VK_A
    Start-Sleep -Milliseconds 300
    Send-Combo $VK_CTRL $VK_C
    Start-Sleep -Milliseconds 900

    $t = $null
    try { $t = Get-Clipboard -Raw } catch { }
    if ($t -eq $sentinel) { $t = $null }

    # 收尾：取消选中、把光标放回输入框
    Send-Key $VK_ESC
    $ip = Get-InputPoint $hwnd
    Invoke-Click $ip.X $ip.Y
    if ($null -ne $orig -and $orig -ne '') { try { Set-ClipboardText $orig | Out-Null } catch { } }
    return $t
}

# 去空白后建索引映射，用于容忍换行/空格差异地定位原文位置
function Get-CompactText([string]$s) {
    $sb = New-Object System.Text.StringBuilder
    $map = New-Object 'System.Collections.Generic.List[int]'
    for ($i = 0; $i -lt $s.Length; $i++) {
        if ([char]::IsWhiteSpace($s[$i])) { continue }
        [void]$sb.Append($s[$i])
        $map.Add($i)
    }
    return @{ T = $sb.ToString(); M = $map }
}

function Extract-ReplyText([string]$text, [string]$prompt) {
    if (-not $text) { return '' }
    $text = $text -replace "`r`n", "`n"
    if (-not $prompt) { return $text.Trim() }

    $ct = Get-CompactText $text
    $cp = $prompt -replace '\s', ''
    if ($cp.Length -eq 0) { return $text.Trim() }

    $idx = $ct.T.LastIndexOf($cp)
    if ($idx -lt 0) { return $text.Trim() }

    $endPos = $ct.M[$idx + $cp.Length - 1]
    $reply = $text.Substring($endPos + 1)

    # 砍掉侧栏和底部输入框的界面文字
    foreach ($marker in @('对话摘要', '对话产物', '最近文件', '发消息或创建任务', 'AI 生成可能有误')) {
        $mi = $reply.IndexOf($marker)
        if ($mi -ge 0) { $reply = $reply.Substring(0, $mi) }
    }
    return $reply.Trim()
}

# ---------------------------------------------------------------- 一问一答
function Invoke-Ask {
    $prompt = Get-SourceText
    $p = Get-DoubaoWindow
    if (-not $p) { throw '豆包未运行，先执行: doubao.ps1 start' }
    $hwnd = $p.MainWindowHandle
    $t0 = Get-Date
    $max = if ($Wait -gt 0) { $Wait } else { 300 }
    $script:WaitTimedOut = $false

    Invoke-TypeIntoComposer $prompt -doSend
    Invoke-WaitReply $hwnd $max 25 45
    $settled = -not $script:WaitTimedOut

    $text = Get-ChatText $hwnd
    if (-not $text) { throw '没能从界面复制到会话文本（可能窗口被遮挡或在后台）' }
    $reply = Extract-ReplyText $text $prompt
    $elapsed = [int]((Get-Date) - $t0).TotalSeconds

    $shotPath = $null
    if ($SaveTo) { $shotPath = Save-WindowImage $hwnd $SaveTo }

    if ($Json) {
        $o = [ordered]@{
            ok       = $true
            settled  = $settled
            elapsed  = $elapsed
            reply    = $reply
        }
        if ($shotPath) { $o['screenshot'] = $shotPath }
        $o | ConvertTo-Json -Depth 4 -Compress
    }
    else {
        if ($null -ne $reply -and $reply -ne '') { Write-Output $reply }
        if ($shotPath) { Say "截图：$shotPath" }
    }
}

function Show-Help {
    @"
doubao —— 用命令行驱动豆包工作版

  ask   "问题"             提问 → 等回复 → 打印回复文本（其他 Agent 用这个）
  send  "文本"             填入并回车发送
  fill  "文本"             只填入输入框，不发送
  wait                     等当前这轮回复结束（默认最长 300 秒）
  start                    启动豆包（已在运行则切到前台）
  status                   查看运行状态、窗口标题和位置
  shot  -SaveTo 图片       截取当前窗口
  clear                    清空输入框（先自动备份）

常用参数：
  -Wait 秒数               等回复的上限秒数（ask 默认 300）
  -Json                    ask 以 JSON 输出：{ok,settled,elapsed,reply,screenshot}
  -SaveTo 路径             ask / shot 顺带存一张截图
  -File 路径               从文本文件读取内容
  -NoClear                 保留输入框已有内容，追加粘贴
  -ByButton                用点击发送按钮代替回车
  -Title 关键词            按窗口标题关键词选定目标窗口
  -Quiet                   只输出必要结果（供脚本调用；退出码 0 成功 / 1 失败 / 2 等待超时）
"@ | Write-Output
}

# ---------------------------------------------------------------- 分发
$script:WaitTimedOut = $false
try {
    switch ($Action) {
        'help' { Show-Help }
        'status' { Invoke-Status }
        'start' { Invoke-Start }
        'new' { Invoke-NewChat }
        'shot' { Invoke-Shot }
        'clear' { Invoke-Clear }
        'wait' {
            $p = Get-DoubaoWindow
            if (-not $p) { throw '豆包未运行，先执行: doubao.ps1 start' }
            $max = if ($Wait -gt 0) { $Wait } else { 300 }
            Invoke-WaitReply $p.MainWindowHandle $max 13 6
        }
        'ask' { Invoke-Ask }
        'send' { Invoke-TypeIntoComposer (Get-SourceText) -doSend }
        'fill' { Invoke-TypeIntoComposer (Get-SourceText) -doSend:$false }
    }
    if ($script:WaitTimedOut) { exit 2 }
    exit 0
}
catch {
    Write-Error ("执行失败：" + $_.Exception.Message)
    exit 1
}
