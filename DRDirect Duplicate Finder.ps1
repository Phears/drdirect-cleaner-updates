<#
    DRDirect Duplicate Finder
    ---------------------------------------------------------------
    Finds files that are 100% identical - same size, same SHA-256,
    and verified byte-for-byte - then keeps one copy of each set and
    sends the rest to the Recycle Bin.

    Nothing is deleted permanently. Nothing is removed unless you
    press the button.

    Run:
      powershell.exe -NoProfile -ExecutionPolicy Bypass -File "DRDirect Duplicate Finder.ps1"
#>

[CmdletBinding()]
param(
    [string]$StartFolder,
    [switch]$TestMode,
    [switch]$ScanOnly,
    [switch]$NoShow,
    # Passed by the Cleaner when the copy is on a free try, so this window does
    # not have to work it out for itself and cannot silently get it wrong.
    [switch]$TrialMode,
    # Passed by the Cleaner. Its administrator path opens this window through
    # Explorer, which drops the launcher's hand-off, so this says who opened it.
    [switch]$FromCleaner
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'

# Only one window of this program at a time. A second click (or a double
# click that starts it twice) brings the open window forward and quits.
function Enter-DRSingleWindow {
    param([string]$MutexName, [string]$Title, [switch]$CheckOnly)
    $taken = $false
    try {
        if ($CheckOnly) {
            $existing = $null
            try { $taken = [Threading.Mutex]::TryOpenExisting($MutexName, [ref]$existing); if ($existing) { $existing.Dispose() } }
            catch [UnauthorizedAccessException] { $taken = $true }
        } else {
            $created = $false
            $script:DRSingleWindowMutex = New-Object Threading.Mutex($true, $MutexName, [ref]$created)
            $taken = -not $created
        }
    } catch { return }
    if (-not $taken) { return }
    try {
        if (-not ('DRSingleWindow' -as [type])) {
            Add-Type -TypeDefinition @'
using System; using System.Runtime.InteropServices;
public static class DRSingleWindow {
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr w, int c);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr w);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr w);
}
'@
        }
        # The first copy may still be starting; give its window a few seconds.
        for ($i = 0; $i -lt 20; $i++) {
            $open = Get-Process -Name 'powershell', 'DRDirect*' -ErrorAction SilentlyContinue |
                Where-Object { $_.Id -ne $PID -and $_.MainWindowHandle -ne [IntPtr]::Zero -and $_.MainWindowTitle -eq $Title } |
                Select-Object -First 1
            if ($open) {
                if ([DRSingleWindow]::IsIconic($open.MainWindowHandle)) { [void][DRSingleWindow]::ShowWindow($open.MainWindowHandle, 9) }
                [void][DRSingleWindow]::SetForegroundWindow($open.MainWindowHandle)
                break
            }
            Start-Sleep -Milliseconds 250
        }
    } catch { }
    exit 0
}
if (-not $NoShow -and -not $ScanOnly) { Enter-DRSingleWindow -MutexName 'Global\DRDirectDuplicateFinderWindow' -Title 'DRDirect Duplicate Finder' }

# The updater is a shared file rather than a copy of the same code, so the
# Cleaner and this window always agree on what counts as a newer version.
# Declared before the updater arrives, inlined or from disk, because it decides
# which activation state file this product reads and writes.
$script:DRProduct = 'Duplicate Finder'
# <UPDATER-IMPORT>
# Replaced at build time with the contents of DRDirect Updater.ps1. Loading it
# from disk needed a path that ps2exe does not provide, so it is compiled in.
$script:DRUpdaterLoaded = $false
foreach ($updaterRoot in @($PSScriptRoot, (Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Scripts'))) {
    if ([string]::IsNullOrWhiteSpace($updaterRoot)) { continue }
    $updaterPath = Join-Path $updaterRoot 'DRDirect Updater.ps1'
    if (Test-Path -LiteralPath $updaterPath -PathType Leaf) {
        try { . $updaterPath; $script:DRUpdaterLoaded = $true; break } catch { }
    }
}
# </UPDATER-IMPORT>

# <LOCK-CONFIG>
# Replaced at build time with the PC IDs this copy is for. Left empty here so
# the script still runs from source while you are working on it.
$script:DRAllowedPcIds = @()
$script:DRIsTrialBuild = $false
# </LOCK-CONFIG>

# When this script is run from disk by the launcher rather than from inside the
# compiled exe, the block above is the unlocked source copy and says nothing.
# The launcher passes what it verified, so a free-try build stays a free-try
# build after an update instead of quietly becoming a full one.
if (-not $script:DRAllowedPcIds -or $script:DRAllowedPcIds.Count -eq 0) {
    $handedIds = [Environment]::GetEnvironmentVariable('DRDIRECT_ALLOWED_PC_IDS')
    if ($handedIds) {
        $script:DRAllowedPcIds = @($handedIds -split ',' |
            ForEach-Object { $_.Trim().ToLowerInvariant() } | Where-Object { $_ })
        $script:DRIsTrialBuild =
            ([Environment]::GetEnvironmentVariable('DRDIRECT_TRIAL_BUILD') -eq '1')
    }
}

# This script is published in the public update feed, so a downloaded copy would
# otherwise open as the full Finder with no licence check at all. Only start
# when DRDirect opened it: the compiled exe, a launcher, the Cleaner, test mode,
# or the project folder the licence secret lives in.
$drStartedByDRDirect = [bool]($TestMode -or $FromCleaner -or $script:DRAllowedPcIds.Count -gt 0)
if (-not $drStartedByDRDirect) {
    $drHostName = ''
    try { $drHostName = [Diagnostics.Process]::GetCurrentProcess().ProcessName } catch { }
    $drStartedByDRDirect = @('powershell', 'pwsh', 'powershell_ise') -notcontains $drHostName.ToLowerInvariant()
}
if (-not $drStartedByDRDirect -and -not [string]::IsNullOrWhiteSpace($PSScriptRoot)) {
    $drStartedByDRDirect = Test-Path -LiteralPath (Join-Path $PSScriptRoot 'licence_secret_finder.txt') -PathType Leaf
}
# An update lands here while the older Cleaner is still open, and that Cleaner
# opens this copy without saying who it is until it has been closed and reopened.
if (-not $drStartedByDRDirect -and -not [string]::IsNullOrWhiteSpace($PSScriptRoot) -and
        -not [string]::IsNullOrWhiteSpace($env:LOCALAPPDATA)) {
    $drUpdateFolder = Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Scripts'
    $drStartedByDRDirect = [string]::Equals(
        [IO.Path]::GetFullPath($PSScriptRoot).TrimEnd('\'),
        [IO.Path]::GetFullPath($drUpdateFolder).TrimEnd('\'),
        [StringComparison]::OrdinalIgnoreCase)
}
if (-not $drStartedByDRDirect) {
    $drRefusal = "This file is part of DRDirect Duplicate Finder and cannot be opened on its own." + [Environment]::NewLine + [Environment]::NewLine +
        "Open it from its shortcut, or from the DRDirect PC Cleaner. Don't have it? Contact DRDirect."
    if ($NoShow -or $ScanOnly) {
        Write-Error $drRefusal -ErrorAction Continue
    } else {
        try {
            Add-Type -AssemblyName PresentationFramework
            [Windows.MessageBox]::Show($drRefusal, 'DRDirect Duplicate Finder', 'OK', 'Information') | Out-Null
        } catch { Write-Error $drRefusal -ErrorAction Continue }
    }
    exit 2
}

function Get-DRPcIds {
    # Same identifiers the Cleaner's launcher checks.
    $ids = New-Object System.Collections.Generic.List[string]
    try {
        $uuid = [string](Get-CimInstance Win32_ComputerSystemProduct -ErrorAction Stop).UUID
        $serial = [string](Get-CimInstance Win32_BaseBoard -ErrorAction Stop).SerialNumber
        if ($uuid)   { $ids.Add($uuid.Trim().ToLowerInvariant()) }
        if ($serial) { $ids.Add($serial.Trim().ToLowerInvariant()) }
        if ($uuid -and $serial) {
            $ids.Add(("{0}-{1}" -f $uuid.Trim(), $serial.Trim()).ToLowerInvariant())
        }
        # Dell serials come as ..<serial>. ; the PC ID fetcher leaves the end dots off.
        $bare = ([string]$serial).Trim().Trim('.')
        if ($bare -and $bare -ne $serial.Trim()) {
            $ids.Add($bare.ToLowerInvariant())
            if ($uuid) { $ids.Add(("{0}-{1}" -f $uuid.Trim(), $bare).ToLowerInvariant()) }
        }
    } catch { }
    return $ids
}

if ($script:DRAllowedPcIds.Count -gt 0) {
    $mine = Get-DRPcIds
    $allowed = $false
    foreach ($id in $mine) { if ($script:DRAllowedPcIds -contains $id) { $allowed = $true; break } }
    if (-not $allowed) {
        Add-Type -AssemblyName PresentationFramework
        [Windows.MessageBox]::Show(
            "This copy of the Duplicate Finder is not activated for this PC." + [Environment]::NewLine +
            [Environment]::NewLine + "Contact DRDirect for a copy for this machine.",
            'DRDirect Duplicate Finder', 'OK', 'Information') | Out-Null
        exit 2
    }
}

Add-Type -AssemblyName PresentationFramework
Add-Type -AssemblyName PresentationCore
Add-Type -AssemblyName WindowsBase
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName Microsoft.VisualBasic

# When the Cleaner found that this PC's graphics chip does not draw its windows, this window is drawn without it too, until the PC restarts.
try {
    $drSafeWhen = [datetime]::Parse([string](Get-ItemProperty -LiteralPath 'HKCU:\Software\DRDirect\PC Cleaner' -Name 'SafeDrawingBoot' -ErrorAction Stop).SafeDrawingBoot, [Globalization.CultureInfo]::InvariantCulture, [Globalization.DateTimeStyles]::RoundtripKind)
    $drBooted = [datetime]::UtcNow.AddSeconds(-([Diagnostics.Stopwatch]::GetTimestamp() / [double][Diagnostics.Stopwatch]::Frequency))
    if ([Math]::Abs(($drBooted - $drSafeWhen).TotalMinutes) -lt 10) { [Windows.Media.RenderOptions]::ProcessRenderMode = [Windows.Interop.RenderMode]::SoftwareOnly }
} catch { }

$script:DRLangOff = [bool]($NoShow -or $ScanOnly); $script:DRLangShowErr = [bool]$TestMode

# ---------- French / English ----------
# Every text on screen keeps its English original; DRDirect.Lang shows it in the chosen language and can switch back
# and forth at any time (the button at the top right of the Dashboard). The choice is kept in the registry; before
# anyone has chosen, the Cleaner follows the Windows language. Messages (MessageBox) go through DRDirect.MsgBox.
$script:DRMsgBoxCode = @'
using System;
using System.Windows;
namespace DRDirect
{
    // Black and gold (22 Dec 2026): the colours and controls every small DRDirect window shares.
    public static class Gold
    {
        const string Xaml = @"<ResourceDictionary xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml'>
<LinearGradientBrush x:Key='GoldEdge' StartPoint='0,0' EndPoint='1,1'><GradientStop Color='#FFF6C9' Offset='0'/><GradientStop Color='#F2C24A' Offset='0.18'/><GradientStop Color='#E3A836' Offset='0.36'/><GradientStop Color='#FFE9A0' Offset='0.52'/><GradientStop Color='#C98A1B' Offset='0.7'/><GradientStop Color='#FFDF85' Offset='1'/></LinearGradientBrush>
<LinearGradientBrush x:Key='GoldFace' StartPoint='0,0' EndPoint='0,1'><GradientStop Color='#FFF3BF' Offset='0'/><GradientStop Color='#F6C955' Offset='0.5'/><GradientStop Color='#C98A1B' Offset='1'/></LinearGradientBrush>
<LinearGradientBrush x:Key='BlackPage' StartPoint='0,0' EndPoint='0.35,1'><GradientStop Color='#30333E' Offset='0'/><GradientStop Color='#15171D' Offset='0.5'/><GradientStop Color='#050608' Offset='1'/></LinearGradientBrush>
<LinearGradientBrush x:Key='SteelFace' StartPoint='0,0' EndPoint='0,1'><GradientStop Color='#4A4F5E' Offset='0'/><GradientStop Color='#262A34' Offset='0.5'/><GradientStop Color='#12141A' Offset='1'/></LinearGradientBrush>
<SolidColorBrush x:Key='GoldText' Color='#FFE9A8'/><SolidColorBrush x:Key='GoldHead' Color='#FFD970'/>
<SolidColorBrush x:Key='{x:Static SystemColors.ControlBrushKey}' Color='#14161C'/><SolidColorBrush x:Key='{x:Static SystemColors.ControlLightLightBrushKey}' Color='#14161C'/><SolidColorBrush x:Key='{x:Static SystemColors.WindowBrushKey}' Color='#14161C'/>
<Style TargetType='TextBlock'><Setter Property='Foreground' Value='{StaticResource GoldText}'/></Style>
<Style TargetType='CheckBox'><Setter Property='Foreground' Value='{StaticResource GoldText}'/></Style>
<Style TargetType='GroupBox'><Setter Property='Foreground' Value='{StaticResource GoldHead}'/><Setter Property='BorderBrush' Value='#D9A93A'/><Setter Property='Template'><Setter.Value><ControlTemplate TargetType='GroupBox'><Border CornerRadius='9' BorderBrush='{TemplateBinding BorderBrush}' BorderThickness='1.5' Background='#14FFD970' Padding='8,6'><DockPanel><ContentPresenter DockPanel.Dock='Top' ContentSource='Header' Margin='6,0,0,2' TextElement.FontWeight='Bold'/><ContentPresenter/></DockPanel></Border></ControlTemplate></Setter.Value></Setter></Style>
<Style TargetType='Button'>
<Setter Property='Foreground' Value='{StaticResource GoldText}'/><Setter Property='Background' Value='{StaticResource SteelFace}'/><Setter Property='BorderBrush' Value='{StaticResource GoldEdge}'/><Setter Property='BorderThickness' Value='1.5'/><Setter Property='FontWeight' Value='SemiBold'/><Setter Property='Cursor' Value='Hand'/><Setter Property='Padding' Value='14,5'/>
<Setter Property='Template'><Setter.Value><ControlTemplate TargetType='Button'><Grid>
<Border CornerRadius='9' Background='{TemplateBinding Background}' BorderBrush='{TemplateBinding BorderBrush}' BorderThickness='{TemplateBinding BorderThickness}'/>
<Border x:Name='Light' CornerRadius='9' Background='#33FFFFFF' Opacity='0' IsHitTestVisible='False'/>
<ContentPresenter Margin='{TemplateBinding Padding}' HorizontalAlignment='{TemplateBinding HorizontalContentAlignment}' VerticalAlignment='{TemplateBinding VerticalContentAlignment}' RecognizesAccessKey='True'/></Grid>
<ControlTemplate.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter TargetName='Light' Property='Opacity' Value='1'/></Trigger><Trigger Property='IsKeyboardFocused' Value='True'><Setter TargetName='Light' Property='Opacity' Value='0.6'/></Trigger><Trigger Property='IsPressed' Value='True'><Setter TargetName='Light' Property='Background' Value='#44000000'/><Setter TargetName='Light' Property='Opacity' Value='1'/></Trigger><Trigger Property='IsEnabled' Value='False'><Setter Property='Opacity' Value='0.45'/></Trigger></ControlTemplate.Triggers>
</ControlTemplate></Setter.Value></Setter>
<Style.Triggers><Trigger Property='IsDefault' Value='True'><Setter Property='Background' Value='{StaticResource GoldFace}'/><Setter Property='Foreground' Value='#2A1B00'/></Trigger></Style.Triggers></Style>
<Style TargetType='TextBox'><Setter Property='Background' Value='#1C1F27'/><Setter Property='Foreground' Value='#FFF6DC'/><Setter Property='CaretBrush' Value='#FFD970'/><Setter Property='BorderBrush' Value='#D9A93A'/><Setter Property='SelectionBrush' Value='#C98A1B'/></Style>
<Style TargetType='PasswordBox'><Setter Property='Background' Value='#1C1F27'/><Setter Property='Foreground' Value='#FFF6DC'/><Setter Property='CaretBrush' Value='#FFD970'/><Setter Property='BorderBrush' Value='#D9A93A'/><Setter Property='Padding' Value='4'/></Style>
<Style TargetType='ProgressBar'><Setter Property='Background' Value='#262A34'/><Setter Property='Foreground' Value='#F6C955'/><Setter Property='BorderBrush' Value='#D9A93A'/></Style>
<Style TargetType='ComboBoxItem'><Setter Property='Foreground' Value='{StaticResource GoldText}'/><Setter Property='Padding' Value='10,6'/>
<Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ComboBoxItem'><Border x:Name='B' Background='Transparent' Padding='{TemplateBinding Padding}'><ContentPresenter/></Border><ControlTemplate.Triggers><Trigger Property='IsHighlighted' Value='True'><Setter TargetName='B' Property='Background' Value='#3A3A42'/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
<Style TargetType='ComboBox'><Setter Property='Foreground' Value='{StaticResource GoldText}'/><Setter Property='Padding' Value='10,5'/><Setter Property='ScrollViewer.CanContentScroll' Value='True'/>
<Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ComboBox'><Grid>
<ToggleButton Focusable='False' ClickMode='Press' IsChecked='{Binding IsDropDownOpen, Mode=TwoWay, RelativeSource={RelativeSource TemplatedParent}}'><ToggleButton.Template><ControlTemplate TargetType='ToggleButton'><Border CornerRadius='8' Background='{DynamicResource SteelFace}' BorderBrush='{DynamicResource GoldEdge}' BorderThickness='1.5'><Path HorizontalAlignment='Right' VerticalAlignment='Center' Margin='0,0,10,0' Data='M0,0 L5,5 L10,0' Stroke='#FFD970' StrokeThickness='2'/></Border></ControlTemplate></ToggleButton.Template></ToggleButton>
<Border Padding='0,0,24,0' IsHitTestVisible='False'><ContentPresenter IsHitTestVisible='False' Content='{TemplateBinding SelectionBoxItem}' ContentTemplate='{TemplateBinding SelectionBoxItemTemplate}' Margin='{TemplateBinding Padding}' VerticalAlignment='Center'/></Border>
<Popup x:Name='PART_Popup' Placement='Bottom' AllowsTransparency='True' Focusable='False' IsOpen='{TemplateBinding IsDropDownOpen}'><Border Background='#15171D' BorderBrush='{DynamicResource GoldEdge}' BorderThickness='1.5' CornerRadius='8' Padding='2' MinWidth='{Binding ActualWidth, RelativeSource={RelativeSource TemplatedParent}}' MaxHeight='{TemplateBinding MaxDropDownHeight}'><ScrollViewer VerticalScrollBarVisibility='Auto'><ItemsPresenter/></ScrollViewer></Border></Popup></Grid>
<ControlTemplate.Triggers><Trigger Property='IsEnabled' Value='False'><Setter Property='Opacity' Value='0.45'/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
<ControlTemplate x:Key='ThumbUp' TargetType='Thumb'><Border Margin='4,1' CornerRadius='4' Background='{DynamicResource GoldFace}'/></ControlTemplate>
<ControlTemplate x:Key='ThumbSide' TargetType='Thumb'><Border Margin='1,4' CornerRadius='4' Background='{DynamicResource GoldFace}'/></ControlTemplate>
<ControlTemplate x:Key='Clear' TargetType='RepeatButton'><Border Background='Transparent'/></ControlTemplate>
<Style TargetType='ScrollBar'><Setter Property='Width' Value='16'/><Setter Property='Background' Value='#14161C'/><Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ScrollBar'><Border Background='#14161C'><Track x:Name='PART_Track' IsDirectionReversed='True'><Track.DecreaseRepeatButton><RepeatButton Command='ScrollBar.PageUpCommand' Focusable='False' Template='{StaticResource Clear}'/></Track.DecreaseRepeatButton><Track.Thumb><Thumb Template='{StaticResource ThumbUp}'/></Track.Thumb><Track.IncreaseRepeatButton><RepeatButton Command='ScrollBar.PageDownCommand' Focusable='False' Template='{StaticResource Clear}'/></Track.IncreaseRepeatButton></Track></Border></ControlTemplate></Setter.Value></Setter>
<Style.Triggers><Trigger Property='Orientation' Value='Horizontal'><Setter Property='Width' Value='Auto'/><Setter Property='Height' Value='16'/><Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ScrollBar'><Border Background='#14161C'><Track x:Name='PART_Track'><Track.DecreaseRepeatButton><RepeatButton Command='ScrollBar.PageLeftCommand' Focusable='False' Template='{StaticResource Clear}'/></Track.DecreaseRepeatButton><Track.Thumb><Thumb Template='{StaticResource ThumbSide}'/></Track.Thumb><Track.IncreaseRepeatButton><RepeatButton Command='ScrollBar.PageRightCommand' Focusable='False' Template='{StaticResource Clear}'/></Track.IncreaseRepeatButton></Track></Border></ControlTemplate></Setter.Value></Setter></Trigger></Style.Triggers></Style>
<Style TargetType='ListView'><Setter Property='Background' Value='#0D0F13'/><Setter Property='Foreground' Value='#FFF1CC'/><Setter Property='BorderBrush' Value='{StaticResource GoldEdge}'/><Setter Property='BorderThickness' Value='1.5'/></Style>
<Style x:Key='GoldRow' TargetType='ListViewItem'><Setter Property='Foreground' Value='#FFF1CC'/><Setter Property='Background' Value='Transparent'/><Setter Property='HorizontalContentAlignment' Value='Stretch'/><Setter Property='Padding' Value='2,3'/>
<Setter Property='Template'><Setter.Value><ControlTemplate TargetType='ListViewItem'><Border x:Name='B' Background='{TemplateBinding Background}' BorderBrush='#2A2416' BorderThickness='1' Padding='{TemplateBinding Padding}'><Grid><Border x:Name='L' Margin='-2,-3' Background='#26FFD970' Opacity='0'/><GridViewRowPresenter VerticalAlignment='Center'/></Grid></Border><ControlTemplate.Triggers><Trigger Property='IsMouseOver' Value='True'><Setter TargetName='L' Property='Opacity' Value='0.6'/></Trigger><Trigger Property='IsSelected' Value='True'><Setter TargetName='L' Property='Opacity' Value='1'/><Setter TargetName='B' Property='BorderBrush' Value='#FFD970'/></Trigger></ControlTemplate.Triggers></ControlTemplate></Setter.Value></Setter></Style>
<Style TargetType='ListViewItem' BasedOn='{StaticResource GoldRow}'/>
<Style TargetType='GridViewColumnHeader'><Setter Property='Foreground' Value='{StaticResource GoldHead}'/><Setter Property='FontWeight' Value='SemiBold'/>
<Setter Property='Template'><Setter.Value><ControlTemplate TargetType='GridViewColumnHeader'><Grid><Border x:Name='B' Background='{DynamicResource SteelFace}' BorderBrush='#D9A93A' BorderThickness='0,0,1,1' Padding='8,5'><ContentPresenter HorizontalAlignment='Center' VerticalAlignment='Center'/></Border><Thumb x:Name='PART_HeaderGripper' HorizontalAlignment='Right' Width='10' Margin='0,0,-5,0' Cursor='SizeWE'><Thumb.Template><ControlTemplate TargetType='Thumb'><Border Background='Transparent'/></ControlTemplate></Thumb.Template></Thumb></Grid></ControlTemplate></Setter.Value></Setter></Style>
</ResourceDictionary>";
        public static ResourceDictionary Styles() { return (ResourceDictionary)System.Windows.Markup.XamlReader.Parse(Xaml); }
        [System.Runtime.InteropServices.DllImport("dwmapi.dll")] static extern int DwmSetWindowAttribute(IntPtr h, int what, ref int value, int size);
        // The title bar too: dark on Windows 10, black with gold words on Windows 11. Older Windows keeps its own.
        static void Bar(Window w)
        {
            try
            {
                IntPtr h = new System.Windows.Interop.WindowInteropHelper(w).Handle; if (h == IntPtr.Zero) return;
                int on = 1, black = 0x171515, gold = 0x70D9FF;
                DwmSetWindowAttribute(h, 20, ref on, 4); DwmSetWindowAttribute(h, 35, ref black, 4); DwmSetWindowAttribute(h, 36, ref gold, 4);
            }
            catch { }
        }
        // Paints a small window black and gold. If anything goes wrong the window simply keeps its old look.
        public static void Dress(Window w)
        {
            try
            {
                w.Resources.MergedDictionaries.Add(Styles());
                w.Background = (System.Windows.Media.Brush)w.FindResource("BlackPage");
                w.Foreground = (System.Windows.Media.Brush)w.FindResource("GoldText");
                Bar(w); w.SourceInitialized += delegate { Bar(w); };
            }
            catch { }
        }
    }
    // MessageBox.Show in black and gold, with the text and title in the chosen language (Tr is set by the language part; English when it is not).
    // It answers exactly like the Windows box. If it cannot be drawn, the Windows box is shown, so no question is ever lost.
    public static class MsgBox
    {
        public static Func<string, string> Tr;
        static string T(string s) { Func<string, string> f = Tr; if (f == null || s == null) return s; try { return f(s); } catch { return s; } }
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern IntPtr GetActiveWindow();
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsIconic(IntPtr h);
        [System.Runtime.InteropServices.DllImport("user32.dll")] static extern bool IsWindowVisible(IntPtr h);
        public static MessageBoxResult Show(string text) { return Box(null, text, "", MessageBoxButton.OK, MessageBoxImage.None, MessageBoxResult.None); }
        public static MessageBoxResult Show(string text, string title) { return Box(null, text, title, MessageBoxButton.OK, MessageBoxImage.None, MessageBoxResult.None); }
        public static MessageBoxResult Show(string text, string title, MessageBoxButton b) { return Box(null, text, title, b, MessageBoxImage.None, MessageBoxResult.None); }
        public static MessageBoxResult Show(string text, string title, MessageBoxButton b, MessageBoxImage i) { return Box(null, text, title, b, i, MessageBoxResult.None); }
        public static MessageBoxResult Show(string text, string title, MessageBoxButton b, MessageBoxImage i, MessageBoxResult r) { return Box(null, text, title, b, i, r); }
        public static MessageBoxResult Show(Window owner, string text) { return Box(owner, text, "", MessageBoxButton.OK, MessageBoxImage.None, MessageBoxResult.None); }
        public static MessageBoxResult Show(Window owner, string text, string title) { return Box(owner, text, title, MessageBoxButton.OK, MessageBoxImage.None, MessageBoxResult.None); }
        public static MessageBoxResult Show(Window owner, string text, string title, MessageBoxButton b) { return Box(owner, text, title, b, MessageBoxImage.None, MessageBoxResult.None); }
        public static MessageBoxResult Show(Window owner, string text, string title, MessageBoxButton b, MessageBoxImage i) { return Box(owner, text, title, b, i, MessageBoxResult.None); }
        public static MessageBoxResult Show(Window owner, string text, string title, MessageBoxButton b, MessageBoxImage i, MessageBoxResult r) { return Box(owner, text, title, b, i, r); }

        const string Page = @"<Window xmlns='http://schemas.microsoft.com/winfx/2006/xaml/presentation' xmlns:x='http://schemas.microsoft.com/winfx/2006/xaml' WindowStyle='None' AllowsTransparency='True' Background='Transparent' ResizeMode='NoResize' SizeToContent='WidthAndHeight' FontFamily='Segoe UI' FontSize='15'>
<Grid Margin='16'><Border CornerRadius='16' Background='#0B0C10'><Border.Effect><DropShadowEffect Color='#FFC23A' BlurRadius='16' ShadowDepth='0' Opacity='0.6'/></Border.Effect></Border>
<Border x:Name='Frame' CornerRadius='16' BorderThickness='3' MinWidth='380' MaxWidth='600'><DockPanel Margin='22,16,22,18'>
<TextBlock x:Name='Head' DockPanel.Dock='Top' FontSize='19' FontWeight='Bold' TextWrapping='Wrap' Margin='0,0,0,10'/>
<Border x:Name='Line' DockPanel.Dock='Top' Height='1.5' Margin='0,0,0,14'/>
<StackPanel x:Name='Keys' DockPanel.Dock='Bottom' Orientation='Horizontal' HorizontalAlignment='Right' Margin='0,18,0,0'/>
<Grid x:Name='Mark' DockPanel.Dock='Left' Width='44' Height='44' Margin='0,0,16,0' VerticalAlignment='Top'><Ellipse x:Name='Ball' StrokeThickness='2'/><TextBlock x:Name='Sign' FontSize='25' FontWeight='Black' HorizontalAlignment='Center' VerticalAlignment='Center' Margin='0,-3,0,0'/></Grid>
<ScrollViewer x:Name='Scroll' VerticalScrollBarVisibility='Auto'><TextBlock x:Name='Words' TextWrapping='Wrap' LineHeight='21' VerticalAlignment='Center'/></ScrollViewer>
</DockPanel></Border></Grid></Window>";

        static MessageBoxResult Box(Window owner, string text, string title, MessageBoxButton b, MessageBoxImage i, MessageBoxResult r)
        {
            text = T(text) ?? ""; title = T(title) ?? "";
            bool shown = false;
            MessageBoxResult answer = MessageBoxResult.None;
            try
            {
                if (System.Threading.Thread.CurrentThread.GetApartmentState() != System.Threading.ApartmentState.STA) return Plain(owner, text, title, b, i, r);
                Window w = (Window)System.Windows.Markup.XamlReader.Parse(Page);
                w.Resources.MergedDictionaries.Add(Gold.Styles());
                System.Windows.Media.Brush gold = (System.Windows.Media.Brush)w.FindResource("GoldEdge");
                System.Windows.Controls.Border frame = (System.Windows.Controls.Border)w.FindName("Frame");
                frame.Background = (System.Windows.Media.Brush)w.FindResource("BlackPage"); frame.BorderBrush = gold;
                ((System.Windows.Controls.Border)w.FindName("Line")).Background = gold;
                System.Windows.Controls.TextBlock head = (System.Windows.Controls.TextBlock)w.FindName("Head");
                head.Foreground = (System.Windows.Media.Brush)w.FindResource("GoldHead"); head.Text = title.Length == 0 ? "DRDirect" : title;
                w.Title = head.Text;
                ((System.Windows.Controls.TextBlock)w.FindName("Words")).Text = text;
                ((System.Windows.Controls.ScrollViewer)w.FindName("Scroll")).MaxHeight = Math.Max(160, SystemParameters.WorkArea.Height - 260);

                System.Windows.Controls.TextBlock sign = (System.Windows.Controls.TextBlock)w.FindName("Sign");
                string mark = null, back = null, ink = "#FFFFFF";
                if (i == MessageBoxImage.Question) { mark = "?"; back = "#1C1F27"; ink = "#FFD970"; }
                else if (i == MessageBoxImage.Warning) { mark = "!"; back = "#FFC23A"; ink = "#2A1B00"; }
                else if (i == MessageBoxImage.Error) { mark = "\u00D7"; back = "#D32020"; }
                else if (i == MessageBoxImage.Information) { mark = "i"; back = "#1C1F27"; ink = "#FFD970"; }
                if (mark == null) ((FrameworkElement)w.FindName("Mark")).Visibility = Visibility.Collapsed;
                else
                {
                    System.Windows.Media.BrushConverter c = new System.Windows.Media.BrushConverter();
                    System.Windows.Shapes.Ellipse ball = (System.Windows.Shapes.Ellipse)w.FindName("Ball");
                    ball.Fill = (System.Windows.Media.Brush)c.ConvertFromString(back); ball.Stroke = gold;
                    sign.Text = mark; sign.Foreground = (System.Windows.Media.Brush)c.ConvertFromString(ink);
                }

                MessageBoxResult[] keys = b == MessageBoxButton.YesNo ? new MessageBoxResult[] { MessageBoxResult.Yes, MessageBoxResult.No }
                    : b == MessageBoxButton.YesNoCancel ? new MessageBoxResult[] { MessageBoxResult.Yes, MessageBoxResult.No, MessageBoxResult.Cancel }
                    : b == MessageBoxButton.OKCancel ? new MessageBoxResult[] { MessageBoxResult.OK, MessageBoxResult.Cancel }
                    : new MessageBoxResult[] { MessageBoxResult.OK };
                // Escape: OK closes an OK box, Cancel answers a box that has Cancel, and a Yes / No box has to be answered - as in Windows.
                MessageBoxResult escape = b == MessageBoxButton.OK ? MessageBoxResult.OK : b == MessageBoxButton.YesNo ? MessageBoxResult.None : MessageBoxResult.Cancel;
                int first = Array.IndexOf(keys, r); if (first < 0) first = 0;
                System.Windows.Controls.StackPanel row = (System.Windows.Controls.StackPanel)w.FindName("Keys");
                System.Windows.Controls.Button start = null;
                for (int n = 0; n < keys.Length; n++)
                {
                    MessageBoxResult mine = keys[n];
                    System.Windows.Controls.Button k = new System.Windows.Controls.Button();
                    k.Content = mine == MessageBoxResult.OK ? "OK" : T(mine.ToString());
                    k.MinWidth = 104; k.Padding = new Thickness(18, 7, 18, 7); k.Margin = new Thickness(n == 0 ? 0 : 12, 0, 0, 0);
                    k.IsDefault = n == first;
                    k.Click += delegate { answer = mine; w.Close(); };
                    row.Children.Add(k);
                    if (n == first) start = k;
                }
                w.PreviewKeyDown += delegate (object s, System.Windows.Input.KeyEventArgs e)
                {
                    if (e.Key == System.Windows.Input.Key.Escape) { e.Handled = true; if (escape != MessageBoxResult.None) { answer = escape; w.Close(); } }
                    else if (e.Key == System.Windows.Input.Key.C && System.Windows.Input.Keyboard.Modifiers == System.Windows.Input.ModifierKeys.Control) { try { Clipboard.SetText(head.Text + "\r\n\r\n" + text); } catch { } e.Handled = true; }
                };
                w.Closing += delegate (object s, System.ComponentModel.CancelEventArgs e) { if (answer == MessageBoxResult.None) { if (escape == MessageBoxResult.None) e.Cancel = true; else answer = escape; } };
                frame.MouseLeftButtonDown += delegate { try { w.DragMove(); } catch { } };
                w.ContentRendered += delegate { w.Activate(); if (start != null) start.Focus(); };

                IntPtr h = owner != null ? new System.Windows.Interop.WindowInteropHelper(owner).Handle : IntPtr.Zero;
                if (h == IntPtr.Zero) h = GetActiveWindow();
                if (h != IntPtr.Zero && IsWindowVisible(h)) new System.Windows.Interop.WindowInteropHelper(w).Owner = h; else h = IntPtr.Zero;
                bool middle = h == IntPtr.Zero || IsIconic(h);
                w.WindowStartupLocation = middle ? WindowStartupLocation.CenterScreen : WindowStartupLocation.CenterOwner;
                w.ShowInTaskbar = h == IntPtr.Zero;
                if (h == IntPtr.Zero) w.Topmost = true;
                try
                {
                    if (i == MessageBoxImage.Error) System.Media.SystemSounds.Hand.Play();
                    else if (i == MessageBoxImage.Warning) System.Media.SystemSounds.Exclamation.Play();
                    else if (i == MessageBoxImage.Information) System.Media.SystemSounds.Asterisk.Play();
                }
                catch { }
                w.Loaded += delegate { shown = true; };
                w.ShowDialog();
                return answer;
            }
            catch
            {
                if (shown && answer != MessageBoxResult.None) return answer;
                return Plain(owner, text, title, b, i, r);
            }
        }
        static MessageBoxResult Plain(Window owner, string text, string title, MessageBoxButton b, MessageBoxImage i, MessageBoxResult r)
        {
            return owner == null ? MessageBox.Show(text, title, b, i, r) : MessageBox.Show(owner, text, title, b, i, r);
        }
    }
}

'@
$script:DRLangCode = @'
using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Threading;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Threading;

namespace DRDirect
{
    // French / English for the whole Cleaner. Every text keeps its English original; what is shown is the
    // French (or English) of it, so the language can be changed back and forth at any time.
    public static class Lang
    {
        // French and Spanish (Dec 2026: Spanish added as the third language). Only one is shown at a time.
        public static bool French;
        public static bool Spanish;
        public static string Code { get { return Spanish ? "es" : (French ? "fr" : "en"); } }
        class Tbl
        {
            public readonly Dictionary<string, string> exact = new Dictionary<string, string>(StringComparer.Ordinal);
            public readonly Dictionary<string, string> exactLoose = new Dictionary<string, string>(StringComparer.OrdinalIgnoreCase);
            public readonly List<Pat> pats = new List<Pat>();
            public readonly List<KeyValuePair<string, string>> frags = new List<KeyValuePair<string, string>>();
            public bool fragsSorted;
        }
        static readonly Tbl frT = new Tbl();
        static readonly Tbl esT = new Tbl();
        static Tbl Cur { get { return Spanish ? esT : frT; } }
        static readonly Dictionary<string, string> cache = new Dictionary<string, string>(StringComparer.Ordinal);
        static readonly object gate = new object();

        class Pat { public Regex Re; public string Fr; public int N; public string Lead; }

        // data: one "English<TAB>French" pair per line; \n inside a text is written as the two characters \n.
        // {0} {1} ... in the English mark parts that change (numbers, names); the French puts them where they belong.
        public static void Load(string data) { LoadInto(frT, data); }
        public static void LoadEs(string data) { LoadInto(esT, data); }
        static void LoadInto(Tbl tb, string data)
        {
            if (string.IsNullOrEmpty(data)) return;
            foreach (string raw in data.Split('\n'))
            {
                string line = raw.TrimEnd('\r');
                if (line.Length == 0 || line.StartsWith("#")) continue;
                int t = line.IndexOf('\t');
                if (t <= 0 || t == line.Length - 1) continue;
                AddTo(tb, line.Substring(0, t).Replace("\\n", "\n"), line.Substring(t + 1).Replace("\\n", "\n"));
            }
        }

        static readonly Regex holder = new Regex(@"\{(\d)\}");
        static readonly Regex hasWords = new Regex("[A-Za-z]{2}");
        // sizes in French: Ko, Mo, Go, To
        static readonly Regex units = new Regex(@"(\d\s?|\d\u00A0)(KB|MB|GB|TB|bytes)\b");
        static string UnitFr(string u) { switch (u) { case "KB": return "Ko"; case "MB": return "Mo"; case "GB": return "Go"; case "TB": return "To"; default: return "octets"; } }

        public static void Add(string en, string fr) { AddTo(frT, en, fr); }
        static void AddTo(Tbl tb, string en, string fr)
        {
            lock (gate)
            {
                cache.Clear();
                en = en.Trim(); fr = fr.Trim();
                if (en.Length == 0) return;
                if (holder.IsMatch(en))
                {
                    StringBuilder sb = new StringBuilder("^");
                    int at = 0, n = 0;
                    foreach (Match m in holder.Matches(en))
                    {
                        sb.Append(Regex.Escape(en.Substring(at, m.Index - at)));
                        sb.Append("(?<p" + m.Groups[1].Value + ">.*?)");
                        at = m.Index + m.Length; n++;
                    }
                    sb.Append(Regex.Escape(en.Substring(at))).Append("$");
                    int lit = holder.Replace(en, "").Trim().Length;
                    if (lit < 3) return;   // a pattern that is nearly all blanks would match anything
                    Pat p = new Pat();
                    p.Re = new Regex(sb.ToString(), RegexOptions.Singleline | RegexOptions.CultureInvariant);
                    p.Fr = fr; p.N = n;
                    Match lead = holder.Match(en);
                    p.Lead = lead.Index > 0 ? en.Substring(0, Math.Min(lead.Index, 6)) : null;
                    tb.pats.Add(p);
                }
                else
                {
                    tb.exact[en] = fr;
                    tb.exactLoose[en] = fr;
                    if (en.Length >= 12 && en.IndexOf('\n') < 0) { tb.frags.Add(new KeyValuePair<string, string>(en, fr)); tb.fragsSorted = false; }
                }
            }
        }

        // The text to show for an English text (the text itself when English is chosen or nothing matches).
        public static string T(string s)
        {
            if (!(French || Spanish) || string.IsNullOrEmpty(s)) return s;
            if (!hasWords.IsMatch(s)) return s;   // numbers, sizes, times: nothing to translate
            lock (gate)
            {
                string r;
                if (cache.TryGetValue(s, out r)) return r;
                r = Translate(s, 0);
                if (!Spanish) r = units.Replace(r, delegate (Match m) { return m.Groups[1].Value + UnitFr(m.Groups[2].Value); });
                if (cache.Count > 20000) cache.Clear();
                cache[s] = r;
                return r;
            }
        }

        static string Translate(string s, int depth)
        {
            string r;
            if (Whole(s, depth, out r)) return r;
            if (s.IndexOf('\n') >= 0)
            {
                string[] lines = s.Split('\n');
                bool any = false;
                for (int i = 0; i < lines.Length; i++)
                {
                    string ln = lines[i]; bool cr = ln.EndsWith("\r"); if (cr) ln = ln.Substring(0, ln.Length - 1);
                    string tr;
                    if (Whole(ln, depth, out tr) || Frag(ln, out tr)) { lines[i] = tr + (cr ? "\r" : ""); any = true; }
                }
                if (any) return string.Join("\n", lines);
                return s;
            }
            if (Frag(s, out r)) return r;
            return s;
        }

        static bool Whole(string s, int depth, out string r)
        {
            r = s;
            string core = s.Trim();
            if (core.Length == 0) return false;
            int li = s.IndexOf(core, StringComparison.Ordinal);
            string lead = s.Substring(0, li), trail = s.Substring(li + core.Length);
            string fr;
            Tbl tb = Cur;
            if (tb.exact.TryGetValue(core, out fr)) { r = lead + fr + trail; return true; }
            if (tb.exactLoose.TryGetValue(core, out fr))
            {
                // the same words in capitals (titles, buttons): the French (or Spanish) in capitals too
                if (core == core.ToUpperInvariant() && Regex.IsMatch(core, "[A-Z]")) fr = fr.ToUpper(CultureInfo.GetCultureInfo(Spanish ? "es-ES" : "fr-CA"));
                r = lead + fr + trail; return true;
            }
            // a text ending in ... or : or . that is otherwise known
            foreach (string end in new string[] { "...", ":", ".", "?", "!" })
            {
                if (core.Length > end.Length + 2 && core.EndsWith(end) && tb.exact.TryGetValue(core.Substring(0, core.Length - end.Length).TrimEnd(), out fr))
                { r = lead + fr + (fr.EndsWith(end) ? "" : (end == ":" || end == "?" || end == "!" ? " " + end : end)) + trail; return true; }
            }
            if (depth > 2) return false;
            foreach (Pat p in tb.pats)
            {
                if (p.Lead != null && !core.StartsWith(p.Lead, StringComparison.Ordinal)) continue;
                Match m = p.Re.Match(core);
                if (!m.Success) continue;
                string o = p.Fr;
                for (int g = 0; g < 10; g++)
                {
                    Group gr = m.Groups["p" + g];
                    if (!gr.Success) continue;
                    string v = gr.Value, tv;
                    if (v.Length > 0 && Regex.IsMatch(v, "[A-Za-z]{2}")) { tv = Translate(v, depth + 1); } else tv = v;
                    o = o.Replace("{" + g + "}", tv);
                }
                r = lead + o + trail; return true;
            }
            return false;
        }

        // Known sentences inside a longer text (texts put together from pieces).
        static bool Frag(string s, out string r)
        {
            r = s;
            if (s.Length < 12) return false;
            if (s.IndexOf(":\\", StringComparison.Ordinal) >= 0 || s.IndexOf("\\", StringComparison.Ordinal) >= 0) return false;   // a file or folder path stays as it is
            Tbl tb = Cur;
            if (!tb.fragsSorted) { tb.frags.Sort(delegate (KeyValuePair<string, string> a, KeyValuePair<string, string> b) { return b.Key.Length.CompareTo(a.Key.Length); }); tb.fragsSorted = true; }
            string o = s; bool any = false;
            foreach (KeyValuePair<string, string> kv in tb.frags)
            {
                if (kv.Key.Length > o.Length) continue;
                if (o.IndexOf(kv.Key, StringComparison.Ordinal) >= 0) { o = o.Replace(kv.Key, kv.Value); any = true; }
            }
            r = o; return any;
        }

        // ---------------- on screen ----------------
        class Rec { public string Orig; public string Shown; }
        static readonly ConditionalWeakTable<DependencyObject, Dictionary<DependencyProperty, Rec>> recs = new ConditionalWeakTable<DependencyObject, Dictionary<DependencyProperty, Rec>>();
        static readonly List<KeyValuePair<WeakReference, DependencyProperty>> live = new List<KeyValuePair<WeakReference, DependencyProperty>>();
        static bool hooked;
        public static event EventHandler Changed;

        public static void Hook()
        {
            if (hooked) return;
            hooked = true;
            // Loaded only reaches elements that have their own Loaded handler, so the first layout (SizeChanged, which
            // every element gets when it is first shown) is used to find each text; Loaded is kept for the rest.
            EventManager.RegisterClassHandler(typeof(FrameworkElement), FrameworkElement.SizeChangedEvent, new SizeChangedEventHandler(OnSized), true);
            EventManager.RegisterClassHandler(typeof(FrameworkElement), FrameworkElement.LoadedEvent, new RoutedEventHandler(OnLoaded), true);
            EventManager.RegisterClassHandler(typeof(ToolTip), ToolTip.OpenedEvent, new RoutedEventHandler(OnLoaded), true);
        }

        static void OnLoaded(object sender, RoutedEventArgs e)
        {
            try { Visit(sender as DependencyObject); } catch { }
        }

        static void OnSized(object sender, SizeChangedEventArgs e)
        {
            try { Visit(sender as DependencyObject); } catch { }
        }

        // Every text inside an element that is already on screen (used once for each window, as a safety net).
        public static void VisitTree(DependencyObject root)
        {
            if (root == null) return;
            try
            {
                Visit(root);
                int n = System.Windows.Media.VisualTreeHelper.GetChildrenCount(root);
                for (int i = 0; i < n; i++) VisitTree(System.Windows.Media.VisualTreeHelper.GetChild(root, i));
            }
            catch { }
        }

        static void Visit(DependencyObject d)
        {
            if (d == null) return;
            TextBlock tb = d as TextBlock;
            if (tb != null)
            {
                // A text shown from a button's or list's own text (bound): change what is shown.
                if (System.Windows.Data.BindingOperations.IsDataBound(tb, TextBlock.TextProperty)) { Watch(tb, TextBlock.TextProperty); return; }
                // Otherwise the words live in the TextBlock's pieces (Runs), even a plain Text="..." has one.
                // Only the pieces are changed, so coloured parts keep their colours. When the program puts new
                // text in, the TextBlock's text changes and its new pieces are picked up here again.
                HookTextBlock(tb);
                VisitInlines(tb);
                return;
            }
            Dictionary<DependencyProperty, Rec> seen;
            if (recs.TryGetValue(d, out seen) && seen.Count > 0) return;
            TextBox tx = d as TextBox;
            if (tx != null) { if (tx.IsReadOnly) Watch(tx, TextBox.TextProperty); return; }
            Window w = d as Window;
            if (w != null) { Watch(w, Window.TitleProperty); return; }
            FrameworkElement fe = d as FrameworkElement;
            if (fe != null && fe.ToolTip is string) Watch(fe, FrameworkElement.ToolTipProperty);
        }

        static readonly ConditionalWeakTable<TextBlock, object> tbHooked = new ConditionalWeakTable<TextBlock, object>();
        static ConditionalWeakTable<TextBlock, object> tbPending = new ConditionalWeakTable<TextBlock, object>();
        static void HookTextBlock(TextBlock tb)
        {
            object o;
            if (tbHooked.TryGetValue(tb, out o)) return;
            tbHooked.Add(tb, new object());
            DependencyPropertyDescriptor dpd = DependencyPropertyDescriptor.FromProperty(TextBlock.TextProperty, typeof(TextBlock));
            if (dpd != null) dpd.AddValueChanged(tb, delegate (object s, EventArgs a)
            {
                if (applying) return;
                // The program may be in the middle of adding pieces (Inlines.Clear / Add): changing a piece now can break
                // its next Add. So the new pieces are translated just after, before the screen is drawn.
                object pend;
                if (tbPending.TryGetValue(tb, out pend)) return;
                tbPending.Add(tb, new object());
                try
                {
                    tb.Dispatcher.BeginInvoke(DispatcherPriority.Normal, new Action(delegate ()
                    {
                        tbPending.Remove(tb);
                        try { VisitInlines(tb); } catch { }
                    }));
                }
                catch { tbPending.Remove(tb); }
            });
        }

        static void VisitInlines(TextBlock tb)
        {
            List<Inline> list = new List<Inline>();
            foreach (Inline il in tb.Inlines) list.Add(il);
            foreach (Inline il in list) VisitInline(il);
        }

        static void VisitInline(Inline il)
        {
            Run r = il as Run;
            if (r != null) { Watch(r, Run.TextProperty); return; }
            Span sp = il as Span;
            if (sp != null) foreach (Inline c in sp.Inlines) VisitInline(c);
        }

        static void Watch(DependencyObject d, DependencyProperty dp)
        {
            Dictionary<DependencyProperty, Rec> map = recs.GetOrCreateValue(d);
            if (!map.ContainsKey(dp))
            {
                map[dp] = null;
                DependencyPropertyDescriptor dpd = DependencyPropertyDescriptor.FromProperty(dp, d.GetType());
                if (dpd != null) dpd.AddValueChanged(d, delegate (object s, EventArgs a) { try { Apply(d, dp); } catch { } });
                lock (live) { live.Add(new KeyValuePair<WeakReference, DependencyProperty>(new WeakReference(d), dp)); }
            }
            Apply(d, dp);
        }

        // While a text is being changed, the change it causes (the TextBlock noticing its piece changed) is ignored,
        // so it can never loop.
        [ThreadStatic] static bool applying;

        static void Apply(DependencyObject d, DependencyProperty dp)
        {
            if (applying) return;
            applying = true;
            try { ApplyNow(d, dp); } finally { applying = false; }
        }

        static void ApplyNow(DependencyObject d, DependencyProperty dp)
        {
            string cur = d.GetValue(dp) as string;
            if (cur == null) return;
            Dictionary<DependencyProperty, Rec> map = recs.GetOrCreateValue(d);
            Rec rec; map.TryGetValue(dp, out rec);
            string orig = (rec != null && cur == rec.Shown) ? rec.Orig : cur;
            string want = (French || Spanish) ? T(orig) : orig;
            if (rec == null) { rec = new Rec(); map[dp] = rec; }
            rec.Orig = orig; rec.Shown = want;
            if (!string.Equals(want, cur, StringComparison.Ordinal)) d.SetCurrentValue(dp, want);
        }

        // Change the language now: every text already on screen follows at once.
        public static void Set(bool french) { SetCode(french ? "fr" : "en"); }
        public static void SetCode(string code)
        {
            French = code == "fr";
            Spanish = code == "es";
            lock (gate) { cache.Clear(); }
            List<KeyValuePair<WeakReference, DependencyProperty>> copy;
            lock (live) { live.RemoveAll(delegate (KeyValuePair<WeakReference, DependencyProperty> k) { return !k.Key.IsAlive; }); copy = new List<KeyValuePair<WeakReference, DependencyProperty>>(live); }
            foreach (KeyValuePair<WeakReference, DependencyProperty> k in copy)
            {
                DependencyObject d = k.Key.Target as DependencyObject;
                if (d == null) continue;
                try { if (d.CheckAccess()) Apply(d, k.Value); else d.Dispatcher.BeginInvoke(new Action(delegate () { try { Apply(d, k.Value); } catch { } })); } catch { }
            }
            EventHandler h = Changed; if (h != null) h(null, EventArgs.Empty);
        }
    }
}

'@
$script:DRLangData = @'
"DRDirect Clone & Backup is done. Your PC will {0} in 60 seconds."	« DRDirect Copie et sauvegarde a terminé. Votre PC va {0} dans 60 secondes. »
"Turn everything back on" is also picked, so it runs last and undoes the AI settings you turned off. Pick one or the other.	« Tout réactiver » est aussi coché : il passe en dernier et annule les réglages d’IA que vous avez désactivés. Choisissez l’un ou l’autre.
'Show available updates' only lists what is out of date. 'Update all apps' runs winget upgrade --all after you confirm. Progress is shown in a console window.	« Voir les mises à jour disponibles » liste seulement ce qui n’est pas à jour. « Mettre à jour toutes les applis » lance winget upgrade --all après votre confirmation. La progression s’affiche dans une fenêtre de console.
'{0}' did not match its published checksum and was discarded.	« {0} » ne correspondait pas à sa somme de contrôle publiée et a été rejeté.
(3 choices)	(3 choix)
(Test mode: nothing is read or written. This only shows the animation.)	(Mode test : rien n’est lu ni écrit. Seule l’animation est montrée.)
(becomes the Rescue USB)	(devient la clé USB de secours)
(every block is tested)	(chaque bloc est vérifié)
(from the Rescue USB {0})	(depuis la clé USB de secours {0})
(gets the copy)	(reçoit la copie)
(gets the image back)	(reçoit la sauvegarde)
(made first on this PC, from Microsoft's downloads)	(créé d’abord sur ce PC, à partir des téléchargements de Microsoft)
(one file, opens only on this PC)	(un seul fichier, s’ouvre seulement sur ce PC)
(only read, nothing changes)	(lecture seulement, rien ne change)
(starts this PC without Windows)	(démarre ce PC sans Windows)
(the dock or case hides it)	(la station d’accueil ou le boîtier le cache)
(what you saved before)	(ce que vous avez sauvegardé avant)
(you choose)	(vous choisissez)
, {0} could not be erased	, {0} n’ont pas pu être effacés
-  Do not unplug the USB stick or turn off the PC while it is being made.	-  Ne débranchez pas la clé USB et n’éteignez pas le PC pendant sa création.
-  Only USB sticks are offered. Your Windows drive and other drives inside the PC are never touched.	-  Seules les clés USB sont proposées. Votre disque Windows et les autres disques du PC ne sont jamais touchés.
-  Use an empty USB stick, or copy anything you want to keep off it first.	-  Utilisez une clé USB vide, ou copiez d’abord ailleurs ce que vous voulez garder.
-  Windows drive	-  disque Windows
-  {0} could not be removed (in use or protected)	-  {0} n’a pas pu être retiré (en cours d’utilisation ou protégé)
-  {0} skipped as Windows or program files	-  {0} ignoré(s) : fichiers de Windows ou de programmes
- In bad cases Windows may have trouble starting.	- Dans les pires cas, Windows peut avoir du mal à démarrer.
- No description was published for this version.	- Aucune description n’a été publiée pour cette version.
- The PC gets slower, and programs can freeze or crash.	- Le PC ralentit, et les programmes peuvent figer ou planter.
- The program: {0}	- Le programme : {0}
- Windows updates can fail to install, so the PC misses security fixes.	- Les mises à jour de Windows peuvent échouer, et le PC manque des correctifs de sécurité.
- YOU COULD LOSE DATA: files you are saving can fail to save or be damaged, and a crash while the drive is full can lose work you have not saved.	- VOUS POURRIEZ PERDRE DES DONNÉES : les fichiers en cours d’enregistrement peuvent ne pas s’enregistrer ou être endommagés, et un plantage quand le disque est plein peut faire perdre le travail non enregistré.
- now on	- maintenant activé
... (output truncated)	... (sortie tronquée)
...and {0} more	...et {0} de plus
0 bytes	0 octet
0 selected	0 sélectionné
1 day	1 jour
1 day left	1 jour restant
1 days ago	il y a 1 jour
1 hour	1 heure
1 min to start	1 min pour démarrer
1 thing needs attention	1 chose demande votre attention
1.  Performance Monitor  -  live line graphs	1.  Analyseur de performances  -  graphiques en direct
1.  Pick the USB stick	1.  Choisissez la clé USB
1.  Pick the backup file	1.  Choisissez le fichier de sauvegarde
1.  Pick the backup file to check	1.  Choisissez le fichier de sauvegarde à vérifier
1.  Pick the drive to copy	1.  Choisissez le disque à copier
1.  Pick the drive to save	1.  Choisissez le disque à sauvegarder
1. Accept Microsoft's licence terms.	1. Acceptez les termes de licence de Microsoft.
100 KB (recommended)	100 Ko (recommandé)
14 days left	14 jours restants
1st window	1re fenêtre
2.  Pick the drive that gets the copy	2.  Choisissez le disque qui reçoit la copie
2.  Pick the drive to put it back on	2.  Choisissez le disque où la remettre
2.  Resource Monitor  -  what is slowing the PC down	2.  Moniteur de ressources  -  ce qui ralentit le PC
2.  Where the backup goes (picked for you - Browse only to change it)	2.  Où va la sauvegarde (choisi pour vous - Parcourir seulement pour le changer)
2.  Yes, make the Rescue USB on {0}	2.  Oui, créer la clé USB de secours sur {0}
2.  Yes, make the Rescue system, erase and format {0} and make the Rescue USB	2.  Oui, créer le système de secours, effacer et formater {0} et créer la clé USB de secours
2. Choose USB flash drive.	2. Choisissez « Disque mémoire flash USB ».
2nd window	2e fenêtre
3.  Reliability Monitor  -  day-by-day crash chart	3.  Moniteur de fiabilité  -  graphique des plantages jour par jour
3.  Yes, put it back on {0}	3.  Oui, la remettre sur {0}
3.  Yes, put the copy on {0}	3.  Oui, mettre la copie sur {0}
3. Pick your USB stick.	3. Choisissez votre clé USB.
3D look	Effet 3D
4.  Health report  -  60-second check, warnings at the top	4.  Rapport de santé  -  vérification de 60 secondes, avertissements en haut
5.  Reset Reliability Monitor...	5.  Réinitialiser le Moniteur de fiabilité...
A MUCH DEEPER, BETTER CLEANING. It reduces how much companies and websites can track and check up on what you do on this PC.	UN NETTOYAGE BEAUCOUP PLUS PROFOND ET MEILLEUR. Il réduit ce que les entreprises et les sites Web peuvent suivre et surveiller de ce que vous faites sur ce PC.
A PHP program on this PC has a known security gap that has a free fix.	Un programme PHP sur ce PC a une faille de sécurité connue, avec un correctif gratuit.
A Windows restore point is saved first when possible, and the Cleaner keeps backups of the settings it changes. Your files, passwords and logins are not touched.	Un point de restauration Windows est créé d’abord quand c’est possible, et le Cleaner garde une copie des réglages qu’il change. Vos fichiers, mots de passe et connexions ne sont pas touchés.
A Windows restore point was saved before any change.	Un point de restauration Windows a été créé avant tout changement.
A chosen drive is no longer there.	Un disque choisi n’est plus là.
A deep drive test is a long test. Windows keeps running, but the PC may feel slower. Only tick it if you are ready to wait.	Un test approfondi du disque est long. Windows continue de fonctionner, mais le PC peut sembler plus lent. Cochez-le seulement si vous êtes prêt à attendre.
A drive reports a problem	Un disque signale un problème
A new version of DRDirect PC Cleaner is ready	Une nouvelle version de DRDirect Nettoyeur PC est prête
A partition does not fit on the target drive, so nothing was copied.	Une partition n’entre pas sur le disque cible, donc rien n’a été copié.
A partition would land on an uneven place on the target, so nothing was copied.	Une partition tomberait à un endroit mal aligné sur la cible, donc rien n’a été copié.
A proxy server is switched on: {0}. Normal at some workplaces, but spyware also uses this to watch your traffic.	Un serveur proxy est activé : {0}. C’est normal dans certains milieux de travail, mais les logiciels espions s’en servent aussi pour surveiller votre trafic.
A restart is a good idea.	Un redémarrage serait une bonne idée.
A restart is needed to finish. Click Restart now when you are ready. Windows will not restart by itself.	Un redémarrage est nécessaire pour terminer. Cliquez sur Redémarrer maintenant quand vous êtes prêt. Windows ne redémarrera pas tout seul.
A restart is waiting to finish installing updates.	Un redémarrage est en attente pour finir d’installer des mises à jour.
A restart is waiting to finish updates	Un redémarrage est en attente pour finir des mises à jour
A search is still running.	Une recherche est encore en cours.
A separate program. Contact DRDirect for a copy.	Un programme séparé. Contactez DRDirect pour en obtenir une copie.
AAC audio	Audio AAC
ADVANCED SCAN	ANALYSE AVANCÉE
AI is now off in Firefox. Close Firefox completely and open it again.	L’IA est maintenant désactivée dans Firefox. Fermez Firefox complètement et rouvrez-le.
AI is still on	L’IA est encore active
AI is turned off	L’IA est désactivée
AI model downloaded by {0}: {1}	Modèle d’IA téléchargé par {0} : {1}
AI models are still on this PC	Des modèles d’IA sont encore sur ce PC
AI settings are back to how they were for: {0}. Close and reopen those browsers. Removed apps come back with their own "Reinstall" button.	Les réglages d’IA sont revenus comme avant pour : {0}. Fermez et rouvrez ces navigateurs. Les applis retirées reviennent avec leur propre bouton « Réinstaller ».
AI websites are blocked	Les sites d’IA sont bloqués
AI websites are still open in	Les sites d’IA sont encore ouverts dans
AI websites in	Sites d’IA dans
AI websites: blocked in every browser	Sites d’IA : bloqués dans tous les navigateurs
AI websites: open in {0}	Sites d’IA : ouverts dans {0}
AIFF audio	Audio AIFF
ALAC audio	Audio ALAC
AND MORE!	ET PLUS ENCORE !
APE audio	Audio APE
ASF video	Vidéo ASF
ASKS FIRST	DEMANDE D’ABORD
AVI video	Vidéo AVI
About	À propos
About my PC	À propos de mon PC
About the DRDirect Uninstaller	À propos du désinstalleur DRDirect
About {0} to copy.{1}	Environ {0} à copier.{1}
Accept and install	Accepter et installer
Activate	Activer
Activated	Activé
Activated until {0}.	Activé jusqu’au {0}.
Activated. Close and reopen the Duplicate Finder.	Activé. Fermez puis rouvrez le Duplicate Finder.
Activated. Reopen the Duplicate Finder to use every category.	Activé. Rouvrez le Duplicate Finder pour utiliser toutes les catégories.
Activated. Restart the Cleaner to lift the limits.	Activé. Redémarrez le Cleaner pour lever les limites.
Activated. Restart the Cleaner to lift the trial limits.	Activé. Redémarrez le Cleaner pour lever les limites de l’essai.
Activation code	Code d’activation
Activation is not available in this copy.	L’activation n’est pas offerte dans cette copie.
Active	Actif
Adapter	Adaptateur
Add	Ajouter
Added: {0}	Ajouté : {0}
Adding Windows install or repair to the start-up menu...	Ajout de l’installation ou réparation de Windows au menu de démarrage...
Administrator	Administrateur
Administrator permission is required to restart Windows.	La permission d’administrateur est nécessaire pour redémarrer Windows.
Adobe Acrobat AI Assistant: {0}	Assistant IA d’Adobe Acrobat : {0}
Adobe Acrobat: turn AI Assistant back on	Adobe Acrobat : réactiver l’Assistant IA
Adobe Acrobat: turn off AI Assistant	Adobe Acrobat : désactiver l’Assistant IA
Advanced	Avancé
Advanced removal	Retrait avancé
Advanced removal of the ticked program	Retrait avancé du programme coché
Advanced removal...	Retrait avancé...
Advanced; Explorer restarts to rebuild it	Avancé ; l’Explorateur redémarre pour le refaire
Advanced; Windows rebuilds this cache	Avancé ; Windows refait ce cache
After the Recycle Bin is emptied, wipes the free space on SSD and NVMe drives so deleted files cannot be brought back, even with recovery programs. Files you still have are not touched. Hard drives are skipped.	Après le vidage de la Corbeille, nettoie l’espace libre des disques SSD et NVMe pour que les fichiers supprimés ne puissent pas être récupérés, même avec des programmes de récupération. Les fichiers que vous gardez ne sont pas touchés. Les disques durs sont ignorés.
Age in use: about {0} of running time ({1} hours).	Âge d’utilisation : environ {0} de fonctionnement ({1} heures).
Agree	D’accord
All	Tout
All Activated	Tout est activé
All Windows system files are fine. Nothing needed repairing.	Tous les fichiers système de Windows sont corrects. Rien n’avait besoin d’être réparé.
All checks finished. Nothing was changed. Click View results to choose what to clean.	Toutes les vérifications sont terminées. Rien n’a été changé. Cliquez sur Voir les résultats pour choisir quoi nettoyer.
All good. You can check again any time.	Tout va bien. Vous pouvez revérifier à tout moment.
All network components were reset successfully. One last step: please save your work and restart Windows. The new Winsock and TCP/IP settings only become active after a restart.	Tous les composants réseau ont été réinitialisés. Une dernière étape : enregistrez votre travail et redémarrez Windows. Les nouveaux réglages Winsock et TCP/IP ne s’appliquent qu’après un redémarrage.
All protection is on. Nothing was changed.	Toute la protection est active. Rien n’a été changé.
All users	Tous les utilisateurs
All {0} drive(s) are in great health	Les {0} disque(s) sont en très bonne santé
Allow the DRDirect Uninstaller through Controlled folder access?	Autoriser le désinstalleur DRDirect dans l’Accès contrôlé aux dossiers ?
Already installed.	Déjà installé.
Already off: the Claude website is blocked.	Déjà désactivé : le site Claude est bloqué.
Already on - the Cleaner has not turned it off on this PC.	Déjà activé - le Cleaner ne l’a pas désactivé sur ce PC.
Already on - the Cleaner has not turned it off.	Déjà activé - le Cleaner ne l’a pas désactivé.
Already removed from this PC.	Déjà retiré de ce PC.
Already uninstalled. Use Reinstall to put it back.	Déjà désinstallé. Utilisez Réinstaller pour le remettre.
Already-installed update installers	Installateurs de mises à jour déjà installées
Also delete my Duplicate Finder licence	Supprimer aussi ma licence du Duplicate Finder
Also delete my reports, licence and safe copies	Supprimer aussi mes rapports, ma licence et mes copies de sécurité
Also put {0} install or repair on this Rescue USB?	Mettre aussi l’installation ou la réparation de {0} sur cette clé USB de secours ?
Also scan drives	Analyser aussi les disques
Also: {0} install or repair, from {1}. Copying Windows takes a while.	Aussi : installation ou réparation de {0}, depuis {1}. La copie de Windows prend un moment.
An automatic proxy script is set: {0}	Un script de proxy automatique est défini : {0}
An error occurred	Une erreur s’est produite
Analysis complete	Analyse terminée
Analysis unavailable	Analyse non disponible
Analyzing this PC	Analyse de ce PC
Another Windows repair ({0}) was still running after {1} minutes, so System File Checker was not started. Restart the PC and run it again.	Une autre réparation Windows ({0}) tournait encore après {1} minutes, donc le Vérificateur des fichiers système n’a pas été lancé. Redémarrez le PC et relancez-le.
Another Windows repair ({0}) was still running after {1} minutes, so {2} was not started. Restart the PC and run it again.	Une autre réparation Windows ({0}) tournait encore après {1} minutes, donc {2} n’a pas été lancé. Redémarrez le PC et relancez-le.
Another free try: one cleanup run and one duplicate category.	Un autre essai gratuit : un nettoyage et une catégorie de doublons.
Any of the Windows firewall, Microsoft Defender real-time protection and Windows Update that is off will be switched back on.	Le pare-feu Windows, la protection en temps réel de Microsoft Defender et Windows Update seront réactivés s’ils sont désactivés.
Any size	Toute taille
App and PowerShell logs	Journaux des applis et de PowerShell
App caches	Caches des applis
App caches (Discord, Spotify, Slack, Teams, Steam)	Caches des applis (Discord, Spotify, Slack, Teams, Steam)
App is installed	L’appli est installée
App is removed	L’appli est retirée
Archives	Archives
Ask DRDirect for a new build.{0}	Demandez une nouvelle version à DRDirect.{0}
Asking Microsoft what drivers are available for this PC. This can take up to a minute.	Demande à Microsoft quels pilotes sont disponibles pour ce PC. Cela peut prendre jusqu’à une minute.
Asking Windows nicely to behave...	On demande gentiment à Windows de bien se tenir...
Asks Windows to release idle memory held by running programs, like PC Manager Boost. Nothing is closed and no data is lost; programs reload what they need.	Demande à Windows de libérer la mémoire inutilisée gardée par les programmes ouverts, comme le Boost de PC Manager. Rien n’est fermé et aucune donnée n’est perdue ; les programmes rechargent ce dont ils ont besoin.
At the same rate of use: very little wear so far, so many years left. Too early to give a closer figure.	Au même rythme d’utilisation : très peu d’usure jusqu’ici, donc de nombreuses années restantes. Trop tôt pour donner un chiffre plus précis.
At the same rate of use: {0}. This is only a rough guess.	Au même rythme d’utilisation : {0}. Ce n’est qu’une estimation approximative.
Attention	Attention
Audiobook	Livre audio
Auto	Auto
Automatic restart failed:	Le redémarrage automatique a échoué :
Available	Disponible
Average speed:   {0}/s	Vitesse moyenne :   {0}/s
BACKUP	SAUVEGARDE
BACKUP FILE	FICHIER DE SAUVEGARDE
BIOS version	Version du BIOS
Back	Retour
Back to simple view	Retour à la vue simple
Back to the Cleaner	Retour au Cleaner
Back to the top of the menu	Retour en haut du menu
Back to top	Retour en haut
Backup file	Fichier de sauvegarde
Backup file back onto a drive	Sauvegarde vers disque
Backup file saved:	Fichier de sauvegarde enregistré :
Battery	Pile
Battery health	Santé de la pile
Bitmap image	Image bitmap
Block AI websites	Bloquer les sites d’IA
Blocks ChatGPT, Gemini, Copilot, Perplexity, DeepSeek, Grok, Meta AI and 15 more AI websites in Edge, Chrome, Brave and Firefox. Claude is left open. Only browsers that are signed in are changed (Brave has no sign-in). The browsers will show "Managed by your organization" while this is on.	Bloque ChatGPT, Gemini, Copilot, Perplexity, DeepSeek, Grok, Meta AI et 15 autres sites d’IA dans Edge, Chrome, Brave et Firefox. Claude reste ouvert. Seuls les navigateurs connectés sont changés (Brave n’a pas de connexion). Les navigateurs afficheront « Géré par votre organisation » tant que c’est actif.
Blocks the Claude website (claude.ai) in Edge, Chrome, Brave and Firefox. The Claude app stays installed and is never touched. Only browsers that are signed in are changed (Brave has no sign-in). Turn it back on any time.	Bloque le site de Claude (claude.ai) dans Edge, Chrome, Brave et Firefox. L’appli Claude reste installée et n’est jamais touchée. Seuls les navigateurs connectés sont changés (Brave n’a pas de connexion). Réactivez-le quand vous voulez.
Brave: turn Leo AI back on	Brave : réactiver Leo AI
Brave: turn off Leo AI	Brave : désactiver Leo AI
Brave: uninstall completely	Brave : désinstaller complètement
Broadcast video	Vidéo de diffusion
Broken programs only	Programmes brisés seulement
Browse	Parcourir
Browse for  ▾	Parcourir  ▾
Browse...	Parcourir...
Browser Assistant	Assistant de navigateur
Browser caches	Caches des navigateurs
Browser home page, search engine and forced extensions: nothing unusual.	Page d’accueil, moteur de recherche et extensions forcées des navigateurs : rien d’inhabituel.
Button error:	Erreur de bouton :
Byte-for-byte	Octet par octet
CAN BE UNDONE	PEUT ÊTRE ANNULÉ
CHECK IT	VÉRIFIER
CHKDSK could not complete the scan of C:. This usually means the volume is unavailable or the disk is failing. Check Event Viewer and the drive health before relying on this result.	CHKDSK n’a pas pu terminer l’analyse de C:. Cela veut souvent dire que le volume n’est pas disponible ou que le disque est en train de lâcher. Vérifiez l’Observateur d’événements et la santé du disque avant de vous fier à ce résultat.
CHKDSK disk check (deep drive test)	Vérification CHKDSK (test approfondi du disque)
CHKDSK finished but did not report a result. This normally means the check was stopped before it ended. The report above, if present, still shows what it found.	CHKDSK a fini sans donner de résultat. Cela veut normalement dire que la vérification a été arrêtée avant la fin. Le rapport ci-dessus, s’il y en a un, montre quand même ce qu’il a trouvé.
CHKDSK finished with an unexpected result code ({0}). The report above, if present, shows what it found.	CHKDSK a fini avec un code de résultat inattendu ({0}). Le rapport ci-dessus, s’il y en a un, montre ce qu’il a trouvé.
CHKDSK found no file system problems on C:.	CHKDSK n’a trouvé aucun problème de système de fichiers sur C:.
CHKDSK found problems on C: and repaired them online. No restart is needed.	CHKDSK a trouvé des problèmes sur C: et les a réparés en direct. Aucun redémarrage n’est nécessaire.
CHKDSK found problems on C: that it cannot repair while Windows is running. They have been logged for offline repair. Run "chkdsk C: /spotfix" from an administrator command prompt and restart when prompted.	CHKDSK a trouvé sur C: des problèmes qu’il ne peut pas réparer pendant que Windows tourne. Ils ont été notés pour une réparation hors ligne. Lancez « chkdsk C: /spotfix » dans une invite de commandes administrateur et redémarrez quand on vous le demande.
CHKDSK reported:	CHKDSK a signalé :
CHOOSE A FOLDER	CHOISIR UN DOSSIER
CLEANING THIS PC	NETTOYAGE DE CE PC
COPY FROM	COPIER DEPUIS
COPY ONTO	COPIER SUR
CSV data	Données CSV
CUSTOM SCAN	ANALYSE PERSONNALISÉE
Cache and logs only; synced files are not touched	Cache et journaux seulement ; les fichiers synchronisés ne sont pas touchés
Cache only; passwords, cookies, and sessions preserved	Cache seulement ; mots de passe, témoins (cookies) et sessions gardés
Camcorder video	Vidéo de caméscope
Cancel	Annuler
Cancel shut down	Annuler l’arrêt
Cancellation requested. The current Windows operation will finish safely.	Annulation demandée. L’opération Windows en cours va se terminer en toute sécurité.
Cancelled - your PC stays on.	Annulé - votre PC reste allumé.
Cannot move on the source drive (error	Impossible de se déplacer sur le disque source (erreur
Cannot move on the target drive (error	Impossible de se déplacer sur le disque cible (erreur
Cannot read the source drive at	Impossible de lire le disque source à
Cannot read the used-space map (error	Impossible de lire la carte de l’espace utilisé (erreur
Cannot tell - check it yourself	Impossible à dire - vérifiez vous-même
Cannot write the image file (error	Impossible d’écrire le fichier de sauvegarde (erreur
Cannot write the target drive at	Impossible d’écrire sur le disque cible à
Canon RAW photo	Photo RAW Canon
Capacity	Capacité
Caution	Prudence
Certificate	Certificat
Certificate check:	Vérification du certificat :
ChatGPT app	Appli ChatGPT
ChatGPT app: uninstall completely	Appli ChatGPT : désinstaller complètement
ChatGPT, Gemini, Copilot and other AI websites are now blocked in {0}, and Claude is left open. Close and reopen the browser. It will show "Managed by your organization" - that is what keeps them blocked. "Turn back on" removes it.	ChatGPT, Gemini, Copilot et les autres sites d’IA sont maintenant bloqués dans {0}, et Claude reste ouvert. Fermez et rouvrez le navigateur. Il affichera « Géré par votre organisation » - c’est ce qui les garde bloqués. « Réactiver » l’enlève.
Check	Vérifier
Check Defender exclusions	Vérifier les exclusions de Defender
Check a backup	Vérifier une sauvegarde
Check a backup file	Vérifier une sauvegarde
Check again	Revérifier
Check all	Tout cocher
Check complete	Vérification terminée
Check for Windows updates and install them now?	Chercher les mises à jour Windows et les installer maintenant ?
Check for driver updates	Chercher des mises à jour de pilotes
Check for problems the next time I start my computer	Rechercher les problèmes au prochain démarrage de l’ordinateur
Check for updates	Rechercher des mises à jour
Check my PC	Vérifier mon PC
Check my RAM	Vérifier ma RAM
Check my drives	Vérifier mes disques
Check my memory	Vérifier ma mémoire
Check my security and privacy	Vérifier ma sécurité et ma confidentialité
Check now	Vérifier maintenant
Check off	Décocher
Check power and heat	Vérifier l’alimentation et la chaleur
Check that the internet is on, then try again.	Vérifiez qu’Internet fonctionne, puis réessayez.
Checked today: all good. No need to check again for now.	Vérifié aujourd’hui : tout va bien. Pas besoin de revérifier pour le moment.
Checked today: something needs attention. Click to check again.	Vérifié aujourd’hui : quelque chose demande votre attention. Cliquez pour revérifier.
Checked: something needs attention. Click to check again.	Vérifié : quelque chose demande votre attention. Cliquez pour revérifier.
Checking	Vérification
Checking Windows system files: {0}% done	Vérification des fichiers système de Windows : {0} % fait
Checking Windows system files…	Vérification des fichiers système de Windows…
Checking behind the sofa for missing files...	On cherche les fichiers perdus derrière le divan...
Checking for updates...	Recherche de mises à jour...
Checking temporary files and browser caches…	Vérification des fichiers temporaires et des caches des navigateurs…
Checking temporary files, browser data, and maintenance settings. Nothing is being changed.	Vérification des fichiers temporaires, des données des navigateurs et des réglages d’entretien. Rien n’est changé.
Checking the download...	Vérification du téléchargement...
Checking your RAM is a long test. Windows has to restart to run it, so save your work first. Only tick it if you are ready to wait. The Cleaner never restarts the PC by itself.	La vérification de la RAM est un long test. Windows doit redémarrer pour le faire, alors enregistrez votre travail d’abord. Cochez-le seulement si vous êtes prêt à attendre. Le Cleaner ne redémarre jamais le PC de lui-même.
Checking…	Vérification…
Checks for Windows 10/11 updates and installs them, in its own window. A restart may be needed afterwards.	Cherche les mises à jour de Windows 10/11 et les installe, dans sa propre fenêtre. Un redémarrage peut être nécessaire ensuite.
Checks that the firewall, virus protection and Windows Update are all switched on. It only looks - nothing is changed.	Vérifie que le pare-feu, l’antivirus et Windows Update sont tous activés. Il ne fait que regarder - rien n’est changé.
Checks the C: file system for corruption while Windows keeps running. Reports what it finds, repairs what is safe to repair, and never schedules a restart.	Vérifie le système de fichiers de C: pendant que Windows tourne. Signale ce qu’il trouve, répare ce qui peut l’être sans risque, et ne programme jamais de redémarrage.
Checks your drives (SSD and NVMe too), memory, processor, heat, security, spyware, startup apps and large files in one go. Nothing is changed.	Vérifie d’un coup vos disques (SSD et NVMe aussi), la mémoire, le processeur, la chaleur, la sécurité, les logiciels espions, les applis au démarrage et les gros fichiers. Rien n’est changé.
Checksum	Somme de contrôle
Chipset, LAN, Wi-Fi, audio and BIOS drivers come from the maker, not Windows Update. This opens their page in your browser. Nothing is downloaded or installed.	Les pilotes du chipset, du réseau, du Wi-Fi, du son et du BIOS viennent du fabricant, pas de Windows Update. Ceci ouvre leur page dans votre navigateur. Rien n’est téléchargé ni installé.
Choose No to do it later. Nothing changes unless you choose Yes.	Choisissez Non pour le faire plus tard. Rien ne change sauf si vous choisissez Oui.
Choose No to restart later yourself. Nothing restarts unless you choose Yes.	Choisissez Non pour redémarrer plus tard vous-même. Rien ne redémarre sauf si vous choisissez Oui.
Choose a drive to copy from and a drive to copy onto.	Choisissez un disque à copier et un disque qui reçoit la copie.
Choose a folder	Choisir un dossier
Choose a folder, or tick a cloud service or a drive to scan.	Choisissez un dossier, ou cochez un service infonuagique ou un disque à analyser.
Choose a level, or select individual tasks below.	Choisissez un niveau, ou sélectionnez des tâches une par une ci-dessous.
Choose cleanup level	Choisir le niveau de nettoyage
Choose one of the program's files	Choisissez un des fichiers du programme
Choose programs	Choisir des programmes
Choose the drive to restore onto.	Choisissez le disque sur lequel restaurer.
Choose the drive to secure.	Choisissez le disque à sauvegarder.
Choose the folder of the program you want to remove	Choisissez le dossier du programme à retirer
Choose the image file to restore.	Choisissez le fichier de sauvegarde à restaurer.
Choose the installer of the program you want to install	Choisissez l’installateur du programme à installer
Choose the program's folder	Choisissez le dossier du programme
Choose the record of the program you want to remove completely	Choisissez le relevé du programme à retirer complètement
Choose the {0} ISO file	Choisissez le fichier ISO de {0}
Choose two different drives.	Choisissez deux disques différents.
Choose where to save the image.	Choisissez où enregistrer la sauvegarde.
Chrome: turn Gemini and AI Mode back on	Chrome : réactiver Gemini et le mode IA
Chrome: turn off Gemini and AI Mode	Chrome : désactiver Gemini et le mode IA
Chrome: uninstall completely	Chrome : désinstaller complètement
Claude app	Appli Claude
Claude app: uninstall completely	Appli Claude : désinstaller complètement
Claude is OFF - claude.ai blocked in your browsers	Claude est DÉSACTIVÉ - claude.ai bloqué dans vos navigateurs
Claude is OFF - website blocked	Claude est DÉSACTIVÉ - site bloqué
Claude is ON - claude.ai is open in your browsers	Claude est ACTIVÉ - claude.ai est ouvert dans vos navigateurs
Claude is ON - website open	Claude est ACTIVÉ - site ouvert
Claude is left alone. Bookmarks, passwords and chats stay in their accounts.	Claude n’est pas touché. Les favoris, mots de passe et conversations restent dans leurs comptes.
Claude website: turn back on	Site de Claude : réactiver
Claude website: turn off	Site de Claude : désactiver
Clean	Nettoyer
Clean my PC	Nettoyer mon PC
Cleaning history	Historique des nettoyages
Cleaning time - press here	Durée du nettoyage - appuyez ici
Cleanup	Nettoyage
Clear ARP cache	Vider le cache ARP
Clear WinHTTP proxy	Effacer le proxy WinHTTP
Clear all filters	Effacer tous les filtres
Clear all history	Effacer tout l’historique
Clear it now?	L’effacer maintenant ?
Clear my ticks	Effacer mes coches
Cleared browser cache {0} of {1}.	Cache de navigateur {0} sur {1} vidé.
Cleared {0} developer cache folder(s).	{0} dossier(s) de cache de développement vidé(s).
Cleared {0} game launcher cache folder(s).	{0} dossier(s) de cache de lanceurs de jeux vidé(s).
Cleared {0} graphics shader cache folder(s).	{0} dossier(s) de cache de shaders graphiques vidé(s).
Cleared {0} {1} cache location(s). Synced files were not touched.	{0} emplacement(s) de cache {1} vidé(s). Les fichiers synchronisés n’ont pas été touchés.
Clears already-installed update installers cached under SoftwareDistribution\Download. Windows re-downloads only what it needs next time.	Vide les installateurs de mises à jour déjà installées, gardés dans SoftwareDistribution\Download. Windows retélécharge seulement ce dont il a besoin la prochaine fois.
Clears cache files while preserving passwords, bookmarks, cookies, and active sessions.	Vide les fichiers de cache en gardant les mots de passe, favoris, témoins (cookies) et sessions ouvertes.
Clears cached thumbnail images. Windows rebuilds them the next time you browse those files.	Vide les miniatures en cache. Windows les refait la prochaine fois que vous parcourez ces fichiers.
Clears saved graphics files from DirectX and the NVIDIA, AMD and Intel drivers. Games rebuild them by themselves, so the first launch afterwards can be choppy for a few seconds.	Vide les fichiers graphiques enregistrés par DirectX et les pilotes NVIDIA, AMD et Intel. Les jeux les refont eux-mêmes, donc le premier lancement ensuite peut saccader quelques secondes.
Clears taskbar jump lists and the Recent Items list. Files you pinned inside an app's jump list are removed too. Taskbar icons and Quick Access folders are kept.	Vide les listes de raccourcis de la barre des tâches et la liste des éléments récents. Les fichiers épinglés dans la liste d’une appli sont aussi retirés. Les icônes de la barre des tâches et les dossiers d’Accès rapide sont gardés.
Clears the Application and System event logs. Removes diagnostic history used for troubleshooting. The Security log is never touched.	Vide les journaux d’événements Application et Système. Retire l’historique de diagnostic utilisé pour le dépannage. Le journal Sécurité n’est jamais touché.
Clears the Microsoft Store and PowerShell logs, including the record of PowerShell commands that were run. Disk and driver logs are left alone so they can still help with troubleshooting.	Vide les journaux du Microsoft Store et de PowerShell, y compris l’historique des commandes PowerShell lancées. Les journaux des disques et pilotes sont gardés pour pouvoir encore aider au dépannage.
Clears the Microsoft Store cache. This fixes a Store that will not open or update. Your apps and purchases are not touched.	Vide le cache du Microsoft Store. Cela répare un Store qui ne s’ouvre pas ou ne se met pas à jour. Vos applis et achats ne sont pas touchés.
Clears the Prefetch cache. Windows rebuilds it and app launches may initially be slower.	Vide le cache Prefetch. Windows le refait et les applis peuvent démarrer un peu plus lentement au début.
Clears the download caches of npm, pip, NuGet, Yarn and Go. Your projects and installed packages are not touched. The next install or build downloads again, so it is slower once.	Vide les caches de téléchargement de npm, pip, NuGet, Yarn et Go. Vos projets et paquets installés ne sont pas touchés. La prochaine installation ou compilation retélécharge, donc elle est plus lente une fois.
Clears the icon cache and restarts Explorer to rebuild it. Fixes blank or wrong icons. The taskbar and desktop will flash off and back on and open folder windows will close. Do not run it while File Explorer is copying or moving files.	Vide le cache des icônes et redémarre l’Explorateur pour le refaire. Répare les icônes vides ou fausses. La barre des tâches et le bureau vont disparaître et revenir, et les fenêtres de dossiers ouvertes vont se fermer. Ne le lancez pas pendant que l’Explorateur copie ou déplace des fichiers.
Clears the list Windows keeps of program names it has shown you. Windows rebuilds it by itself, and no program is removed.	Vide la liste que Windows garde des noms de programmes qu’il vous a montrés. Windows la refait tout seul, et aucun programme n’est retiré.
Clears the list of documents you opened recently. The documents themselves are kept.	Vide la liste des documents ouverts récemment. Les documents eux-mêmes sont gardés.
Clears the local cache and logs Dropbox leaves on this PC. Your synced files are not touched.	Vide le cache local et les journaux que Dropbox laisse sur ce PC. Vos fichiers synchronisés ne sont pas touchés.
Clears the local cache and logs Google Drive leaves on this PC. Your synced files are not touched.	Vide le cache local et les journaux que Google Drive laisse sur ce PC. Vos fichiers synchronisés ne sont pas touchés.
Clears the local cache and logs MEGA leaves on this PC. Your synced files are not touched.	Vide le cache local et les journaux que MEGA laisse sur ce PC. Vos fichiers synchronisés ne sont pas touchés.
Clears the local cache and logs OneDrive leaves on this PC. Your synced files are not touched.	Vide le cache local et les journaux que OneDrive laisse sur ce PC. Vos fichiers synchronisés ne sont pas touchés.
Clears the local cache and logs iCloud leaves on this PC. Your synced files are not touched.	Vide le cache local et les journaux qu’iCloud laisse sur ce PC. Vos fichiers synchronisés ne sont pas touchés.
Clears the log of what Microsoft Defender found and scanned in the past. Defender stays on and keeps protecting this PC; only the history is removed.	Vide le journal de ce que Microsoft Defender a trouvé et analysé dans le passé. Defender reste actif et continue de protéger ce PC ; seul l’historique est retiré.
Clears the peer-to-peer Windows Update cache. Windows rebuilds it as needed.	Vide le cache pair à pair de Windows Update. Windows le refait au besoin.
Clears the temporary cache these apps keep on this PC. They rebuild it by themselves, so the first start afterwards can be a little slower. Logins, chats and downloaded music are not touched.	Vide le cache temporaire que ces applis gardent sur ce PC. Elles le refont elles-mêmes, donc le premier démarrage ensuite peut être un peu plus lent. Les connexions, conversations et musique téléchargée ne sont pas touchées.
Clears the web page caches kept by Steam and the Epic Games launcher. Games, saves and logins are not touched. The launchers rebuild these by themselves, so their store pages may load slowly once.	Vide les caches de pages Web gardés par Steam et le lanceur Epic Games. Les jeux, sauvegardes et connexions ne sont pas touchés. Les lanceurs les refont eux-mêmes, donc leurs pages de magasin peuvent charger lentement une fois.
Clears what you have typed into File Explorer's search box. Your files are untouched.	Efface ce que vous avez tapé dans la recherche de l’Explorateur de fichiers. Vos fichiers ne sont pas touchés.
Click here to see it working	Cliquez ici pour le voir travailler
Click to go to the progress page	Cliquez pour aller à la page de progression
Click to read a short, friendly note	Cliquez pour lire une courte note amicale
Click to see how long each scan takes on this PC	Cliquez pour voir combien de temps prend chaque analyse sur ce PC
Clipboard	Presse-papiers
Clone & Backup	Copie et sauvegarde
Clone & Backup could not open that screen:	Copie et sauvegarde n’a pas pu ouvrir cet écran :
Clone & Backup is not included in this copy of the Cleaner.	Copie et sauvegarde n’est pas inclus dans cette copie du Cleaner.
Close	Fermer
Close Chrome and Edge before running, so the AI model they downloaded can be deleted.	Fermez Chrome et Edge avant de lancer, pour que le modèle d’IA qu’ils ont téléchargé puisse être supprimé.
Close and reopen the program to start using it. No PC restart is needed.	Fermez et rouvrez le programme pour commencer à l’utiliser. Aucun redémarrage du PC n’est nécessaire.
Close first:	Fermez d’abord :
Close them now? (Yes = close them, No = remove anyway, Cancel = stop)	Les fermer maintenant ? (Oui = les fermer, Non = retirer quand même, Annuler = arrêter)
Close this icon	Fermer cette icône
Close your browsers first. Saved passwords and bookmarks are kept. This cannot be undone. DRDirect is not responsible for any sign-in or password you cannot get back.	Fermez d’abord vos navigateurs. Les mots de passe enregistrés et les favoris sont conservés. Ceci ne peut pas être annulé. DRDirect n’est pas responsable des connexions ou mots de passe que vous ne pourriez pas récupérer.
Close {0} first, then you can close the Cleaner.	Fermez d’abord {0}, puis vous pourrez fermer le Cleaner.
Code	Code
Color legend	Légende des couleurs
Columns	Colonnes
Compact browser databases	Compacter les bases de données des navigateurs
Compacted {0} database(s), {1} MB smaller.	{0} base(s) de données compactée(s), {1} Mo de moins.
Comparing {0} possible matches...	Comparaison de {0} correspondances possibles...
Completed	Terminé
Completely removes a program you installed with tracking. Everything is backed up first.	Retire complètement un programme installé avec suivi. Tout est sauvegardé d’abord.
Compressing	Compression
Compressing and locking	Compression et verrouillage
Confidence	Confiance
Confidence rating	Niveau de confiance
Confirm	Confirmer
Confirm removal	Confirmer le retrait
Confirm restart	Confirmer le redémarrage
Confirm shut down	Confirmer l’arrêt
Contact DRDirect for a copy for this machine.	Contactez DRDirect pour une copie pour cet ordinateur.
Contact DRDirect for a key to unlock the {0} on this machine.	Contactez DRDirect pour une clé qui débloque {0} sur cet ordinateur.
Contact DRDirect to be sent an activation code for this machine.	Contactez DRDirect pour recevoir un code d’activation pour cet ordinateur.
Contact DRDirect to buy it. They will send you the program and a code for this machine.	Contactez DRDirect pour l’acheter. On vous enverra le programme et un code pour cet ordinateur.
Contact DRDirect to continue using the {0} on this machine.	Contactez DRDirect pour continuer à utiliser {0} sur cet ordinateur.
Continue	Continuer
Continue?	Continuer ?
Controlled folder access	Accès contrôlé aux dossiers
Cookie cleanup can end active website and webmail sessions.	Le nettoyage des témoins (cookies) peut fermer vos sessions ouvertes sur les sites Web et les courriels.
Cookies and website traces	Témoins (cookies) et traces des sites Web
Copied whole, because they cannot be mapped:	Copiés en entier, car leur contenu ne peut pas être lu :
Copies marked to remove	Copies marquées à retirer
Copilot app	Appli Copilot
Copilot app: uninstall completely	Appli Copilot : désinstaller complètement
Copilot is now off in Edge. Close Edge completely and open it again.	Copilot est maintenant désactivé dans Edge. Fermez Edge complètement et rouvrez-le.
Copying	Copie
Copying Windows Setup failed (robocopy code {0}).	La copie de l’installation de Windows a échoué (code robocopy {0}).
Copying failed (robocopy code {0}). From: {1}  To: {2}	La copie a échoué (code robocopy {0}). De : {1}  Vers : {2}
Copying onto a smaller drive works only for drives with a GPT partition table (all Windows 11 PCs). This drive uses MBR.	La copie sur un disque plus petit fonctionne seulement pour les disques avec une table de partitions GPT (tous les PC Windows 11). Ce disque utilise MBR.
Copying the rescue system...	Copie du système de secours...
Copying {0} (this takes a while)...	Copie de {0} (cela prend un moment)...
Copying {0} Setup...	Copie de l’installation de {0}...
Copying {0} in parts (this takes a while)...	Copie de {0} en plusieurs parties (cela prend un moment)...
Copyright (c) 2026 DRDirect. All rights reserved.	Copyright (c) 2026 DRDirect. Tous droits réservés.
Could not add Windows to the {0} start-up menu.	Impossible d’ajouter Windows au menu de démarrage {0}.
Could not change Notepad's setting (code {0}).	Impossible de changer le réglage du Bloc-notes (code {0}).
Could not check	Vérification impossible
Could not check for updates: {0}	Impossible de rechercher des mises à jour : {0}
Could not clear the Defender history log: {0}	Impossible de vider l’historique de Defender : {0}
Could not clear {0}: {1}	Impossible de vider {0} : {1}
Could not clear:	Impossible d’effacer :
Could not delete	Suppression impossible
Could not delete the report.	Impossible de supprimer le rapport.
Could not download the Setup Wizard:	Impossible de télécharger l’Assistant d’installation :
Could not empty the clipboard: {0}	Impossible de vider le presse-papiers : {0}
Could not find the DRDirect Duplicate Finder beside the application.	Impossible de trouver DRDirect Duplicate Finder à côté de l’application.
Could not fully remove {0}: {1}	Impossible de retirer complètement {0} : {1}
Could not get the update:	Impossible d’obtenir la mise à jour :
Could not install winget:	Impossible d’installer winget :
Could not list the SSD drives: {0}	Impossible de lister les disques SSD : {0}
Could not open Notepad's settings (code {0}).	Impossible d’ouvrir les réglages du Bloc-notes (code {0}).
Could not open Notepad's settings (code {0}). Close Notepad and try again.	Impossible d’ouvrir les réglages du Bloc-notes (code {0}). Fermez le Bloc-notes et réessayez.
Could not open Windows Security: {0}	Impossible d’ouvrir Sécurité Windows : {0}
Could not open that file:	Impossible d’ouvrir ce fichier :
Could not open the DRDirect Uninstaller Program: {0}	Impossible d’ouvrir le programme de désinstallation DRDirect : {0}
Could not open the Microsoft Store: {0}	Impossible d’ouvrir le Microsoft Store : {0}
Could not open the drive for direct copying.	Impossible d’ouvrir le disque pour la copie directe.
Could not reach the update server. You are still running the version you have.	Impossible de joindre le serveur de mise à jour. Vous gardez la version que vous avez.
Could not read	Lecture impossible
Could not read the Store apps:	Impossible de lire les applications du Store :
Could not read the programs:	Impossible de lire les programmes :
Could not read which parts of partition {0} hold data, so nothing was copied. ({1})	Impossible de savoir quelles parties de la partition {0} contiennent des données, donc rien n’a été copié. ({1})
Could not read which parts of partition {0} hold data, so nothing was copied. Open the Imager as administrator and try again. ({1})	Impossible de savoir quelles parties de la partition {0} contiennent des données, donc rien n’a été copié. Ouvrez l’Imager en administrateur et réessayez. ({1})
Could not read which parts of the drive hold data, so nothing was copied. ({0})	Impossible de savoir quelles parties du disque contiennent des données, donc rien n’a été copié. ({0})
Could not read {0}: {1}	Impossible de lire {0} : {1}
Could not remove	Retrait impossible
Could not remove restore point '{0}' (code {1}).	Impossible de retirer le point de restauration « {0} » (code {1}).
Could not remove: {0}	Retrait impossible : {0}
Could not shred the free space on {0}: {1}	Impossible de nettoyer l’espace libre sur {0} : {1}
Could not start its uninstaller:	Impossible de lancer son programme de désinstallation :
Could not start the Duplicate Finder: {0}	Impossible de lancer le Duplicate Finder : {0}
Could not start the installer:	Impossible de lancer l’installateur :
Could not start the update window: {0}	Impossible d’ouvrir la fenêtre de mise à jour : {0}
Could not start the winget install: {0}	Impossible de lancer l’installation de winget : {0}
Could not start winget: {0}	Impossible de lancer winget : {0}
Could not switch to the Cleaner: {0}	Impossible de passer au Cleaner : {0}
Crazy Nutty 3D	3D complètement fou
Create a Rescue USB	Créer une clé USB de secours
Create or replace a Rescue USB	Créer ou remplacer
Create restore point	Créer un point de restauration
Creates a Windows restore point before repair operations when System Protection is available.	Crée un point de restauration Windows avant les réparations quand la Protection du système est disponible.
Current user	Utilisateur actuel
Custom	Personnalisé
Custom (items picked by hand)	Personnalisé (éléments choisis à la main)
Custom selection. Security and drive-health operations remain manual.	Sélection personnalisée. Les opérations de sécurité et de santé des disques restent manuelles.
Customize Copilot key on keyboard	Personnaliser la touche Copilot du clavier
DISM RestoreHealth	DISM RestoreHealth
DISM component cleanup	Nettoyage des composants DISM
DNG RAW photo	Photo RAW DNG
DRDirect App Updater	Mise à jour des applis DRDirect
DRDirect Clone & Backup	DRDirect Copie et sauvegarde
DRDirect Imager - timing of this image	DRDirect Imager - durée de cette sauvegarde
DRDirect PC Cleaner	DRDirect Nettoyeur PC
DRDirect PC Cleaner - Before Maintenance	DRDirect Nettoyeur PC - Avant l’entretien
DRDirect PC Cleaner - Clone & Backup	DRDirect Nettoyeur PC - Copie et sauvegarde
DRDirect PC Cleaner - Maintenance Report	DRDirect Nettoyeur PC - Rapport d’entretien
DRDirect PC Cleaner - Scan refused	DRDirect Nettoyeur PC - Analyse refusée
DRDirect PC Cleaner - Windows install USB	DRDirect Nettoyeur PC - Clé USB d’installation de Windows
DRDirect PC Cleaner - safety point before changes	DRDirect Nettoyeur PC - point de sécurité avant les changements
DRDirect PC Cleaner maintenance completed. Restarting to finish Windows maintenance.	L’entretien de DRDirect Nettoyeur PC est terminé. Redémarrage pour finir l’entretien de Windows.
DRDirect PC Cleaner maintenance completed. Shutting down as you asked.	L’entretien de DRDirect Nettoyeur PC est terminé. Arrêt du PC comme vous l’avez demandé.
DRDirect PC Cleaner update icon	Icône de mise à jour de DRDirect Nettoyeur PC
DRDirect PC Cleaner will now close and open again by itself.	DRDirect Nettoyeur PC va maintenant se fermer et se rouvrir tout seul.
DRDirect PC Cleaner: update ready ({0})	DRDirect Nettoyeur PC : mise à jour prête ({0})
DRDirect Pro Tech Uninstaller	Désinstalleur DRDirect Pro Tech
DRDirect Pro Tech\nUninstaller	Désinstalleur\nDRDirect Pro Tech
DRDirect Rescue USB - Warning	Clé USB de secours DRDirect - Avertissement
DRDirect Rescue system	Système de secours DRDirect
DRDirect Uninstaller	Désinstalleur DRDirect
DRDirect Uninstaller Program	Programme de désinstallation DRDirect
DRDirect Uninstaller is removing {0}	Le désinstalleur DRDirect retire {0}
DRDirect backup file (*.drimg)|*.drimg	Fichier de sauvegarde DRDirect (*.drimg)|*.drimg
DRDirect image (*.drimg)|*.drimg	Sauvegarde DRDirect (*.drimg)|*.drimg
DUPLICATE SETS	GROUPES DE DOUBLONS
DVD video	Vidéo DVD
Danger	Danger
Dashboard	Tableau de bord
Data read:       {0} (empty space is skipped)	Données lues :   {0} (l’espace vide est sauté)
Deep scan: looks for all of the program's leftover files, folders, services and settings in the registry and on the hard drive. System folders and drives are never touched. The extra accounts option also checks the other accounts' AppData folders (files and folders only).	Analyse approfondie : cherche tous les restes du programme (fichiers, dossiers, services et paramètres) dans le registre et sur le disque dur. Les dossiers système et les disques ne sont jamais touchés. L’option des autres comptes vérifie aussi les dossiers AppData des autres comptes (fichiers et dossiers seulement).
Deeper	Plus profond
Defender exclusions on this PC ({0}):	Exclusions de Defender sur ce PC ({0}) :
Defender exclusions: CHECK THESE	Exclusions de Defender : À VÉRIFIER
Defender exclusions: NO PROBLEMS FOUND	Exclusions de Defender : AUCUN PROBLÈME TROUVÉ
Defender full scan	Analyse complète de Defender
Defender history cleared. Defender is still on and protecting this PC.	Historique de Defender vidé. Defender est toujours actif et protège ce PC.
Defender quick scan	Analyse rapide de Defender
Delete	Supprimer
Delete downloaded AI models	Supprimer les modèles d’IA téléchargés
Delete selected	Supprimer la sélection
Delete this report?	Supprimer ce rapport ?
Deleted files and cleared caches cannot be brought back.	Les fichiers supprimés et les caches vidés ne peuvent pas être récupérés.
Deletes older System Restore snapshots, keeping only the most recent one. Reduces how far back you can roll back Windows.	Supprime les anciens points de restauration et garde seulement le plus récent. Réduit jusqu’où vous pouvez ramener Windows en arrière.
Deletes the AI model Chrome and Edge download in the background - often 2 to 4 GB. Close the browser first, and also pick "Turn off" on the Chrome or Edge row, or the browser downloads it again. Only browsers that are signed in are changed.	Supprime le modèle d’IA que Chrome et Edge téléchargent en arrière-plan - souvent 2 à 4 Go. Fermez d’abord le navigateur, et choisissez aussi « Désactiver » sur la ligne Chrome ou Edge, sinon le navigateur le retélécharge. Seuls les navigateurs connectés sont changés.
Delivery Optimization cache	Cache de l’Optimisation de la distribution
Delivery Optimization cache cmdlet is not available on this system.	La commande du cache de l’Optimisation de la distribution n’est pas disponible sur ce système.
Desktop	Bureau
Destructive actions always require final confirmation.	Les actions qui suppriment demandent toujours une confirmation finale.
Details	Détails
Developer caches	Caches de développement
Directional Aid for Users	Aide aux utilisateurs
Disable TCP heuristics	Désactiver l’heuristique TCP
Disabled	Désactivé
Disc image	Image disque
Disk {0}	Disque {0}
Disk {0} is not a USB flash drive. Nothing was changed.	Le disque {0} n’est pas une clé USB. Rien n’a été changé.
Display adapter	Carte graphique
DivX video	Vidéo DivX
Do you want to be able to put this backup back onto a SMALLER drive (for example a 500 GB)?	Voulez-vous pouvoir remettre cette sauvegarde sur un disque PLUS PETIT (par exemple un 500 Go) ?
Do you want to continue?	Voulez-vous continuer ?
Dock: {0} (the dock only passes the drive through; the drive inside is a separate disk)	Station d’accueil : {0} (la station ne fait que relier le disque ; le disque à l’intérieur est un disque séparé)
Docked drive	Disque dans une station d’accueil
Documents	Documents
Don't worry - this is often very easy to fix. A restart often sorts it.	Pas d’inquiétude - c’est souvent très facile à régler. Un redémarrage suffit souvent.
Done	Terminé
Done! The installer added {0} files and {1} settings.	Terminé ! L’installateur a ajouté {0} fichiers et {1} paramètres.
Done. No restart is needed.	Terminé. Aucun redémarrage n’est nécessaire.
Done. Notepad will now open with an empty page.	Terminé. Le Bloc-notes s’ouvrira maintenant sur une page vide.
Done. Nothing was left behind.	Terminé. Il ne reste rien.
Done. Put back {0} items.	Terminé. {0} éléments remis en place.
Done. Restart the PC, then open Reliability Monitor again. The chart can take up to 24 hours to redraw.	Terminé. Redémarrez le PC, puis rouvrez le Moniteur de fiabilité. Le graphique peut prendre jusqu’à 24 heures à se redessiner.
Done. The apps were removed.	Terminé. Les applications ont été retirées.
Download and install it now?	Le télécharger et l’installer maintenant ?
Download caches; tools fetch again when needed	Caches de téléchargement ; les outils retéléchargent au besoin
Download now	Télécharger maintenant
Downloading the Rescue system...	Téléchargement du système de secours...
Downloading the Rescue system... {0}%  ({1} of {2} MB)	Téléchargement du système de secours... {0} %  ({1} sur {2} Mo)
Downloading the Windows 11 Setup Wizard from Microsoft...	Téléchargement de l’Assistant d’installation de Windows 11 depuis Microsoft...
Downloading the new version. On a slow connection this can take a minute or two.	Téléchargement de la nouvelle version. Avec une connexion lente, cela peut prendre une minute ou deux.
Downloading winget from Microsoft...	Téléchargement de winget depuis Microsoft...
Downloads	Téléchargements
Downloads the latest available Microsoft Defender security intelligence.	Télécharge les dernières définitions de sécurité de Microsoft Defender.
Drive	Disque
Drive health check	Vérification de la santé des disques
Drive health checks are read-only and do not schedule repairs or restarts.	Les vérifications de santé des disques ne font que lire et ne programment ni réparation ni redémarrage.
Drive into a backup file	Disque en sauvegarde
Drive onto drive	Disque à disque
Drive {0}: is not on disk {1} any more. Nothing was changed.	Le lecteur {0}: n’est plus sur le disque {1}. Rien n’a été changé.
Driver	Pilote
Driver updates	Mises à jour de pilotes
Dropbox cache	Cache de Dropbox
Duplicate Finder opened in its own window, running as your normal user rather than as administrator.	Le Duplicate Finder s’est ouvert dans sa propre fenêtre, avec votre compte normal plutôt qu’en administrateur.
Duplicate Finder opened in its own window.	Le Duplicate Finder s’est ouvert dans sa propre fenêtre.
Duplicates	Doublons
Duplicates moved to the Recycle Bin.	Doublons déplacés dans la Corbeille.
EVERYTHING on the USB stick you pick will be erased.	TOUT ce qui est sur la clé USB choisie sera effacé.
EXACT DUPLICATE	DOUBLON EXACT
Easy	Facile
Edge is not signed in, so nothing was opened. Sign in to Edge first, then run this again.	Edge n’est pas connecté, donc rien n’a été ouvert. Connectez-vous d’abord à Edge, puis relancez ceci.
Edge is opening. Click the three dots at the top right, open Settings, search for "Copilot" and switch the Copilot button off.	Edge s’ouvre. Cliquez sur les trois points en haut à droite, ouvrez Paramètres, cherchez « Copilot » et désactivez le bouton Copilot.
Edge is opening. Click the three dots at the top right, open Settings, search for "Copilot" and switch the Copilot button on.	Edge s’ouvre. Cliquez sur les trois points en haut à droite, ouvrez Paramètres, cherchez « Copilot » et activez le bouton Copilot.
Edge is opening. Click the three dots at the top right, open Settings, search for "search engine" and pick Google under "Search engine used in the address bar".	Edge s’ouvre. Cliquez sur les trois points en haut à droite, ouvrez Paramètres, cherchez « moteur de recherche » et choisissez Google sous « Moteur de recherche utilisé dans la barre d’adresses ».
Edge is opening. Click the three dots at the top right, open Settings, search for "search engine" and pick Microsoft Bing under "Search engine used in the address bar".	Edge s’ouvre. Cliquez sur les trois points en haut à droite, ouvrez Paramètres, cherchez « moteur de recherche » et choisissez Microsoft Bing sous « Moteur de recherche utilisé dans la barre d’adresses ».
Edge was not found on this PC. Nothing was opened.	Edge n’a pas été trouvé sur ce PC. Rien n’a été ouvert.
Edge: hide the Copilot button	Edge : cacher le bouton Copilot
Edge: show the Copilot button again	Edge : réafficher le bouton Copilot
Edge: turn Copilot back on	Edge : réactiver Copilot
Edge: turn off Copilot	Edge : désactiver Copilot
Edge: uninstall completely	Edge : désinstaller complètement
Edge: use Bing again	Edge : réutiliser Bing
Edge: use Google instead of Bing	Edge : utiliser Google au lieu de Bing
Empties the drop-down list in the Windows Run box (Win+R). Your programs are untouched.	Vide la liste déroulante de la boîte Exécuter de Windows (Win+R). Vos programmes ne sont pas touchés.
Empties whatever you last copied. Nothing else is touched; copy again and it works as before.	Vide ce que vous avez copié en dernier. Rien d’autre n’est touché ; copiez de nouveau et tout fonctionne comme avant.
Enable network-file scanning	Activer l’analyse des fichiers réseau
Enabled	Activé
Enables Microsoft Defender scanning of files accessed over the network.	Active l’analyse par Microsoft Defender des fichiers ouverts par le réseau.
Enter the code DRDirect sent you.	Entrez le code que DRDirect vous a envoyé.
Enter the code first.	Entrez d’abord le code.
Enter the owner password:	Entrez le mot de passe du propriétaire :
Entry	Entrée
Erased website trace {0} of {1}.	Trace de site {0} sur {1} effacée.
Erased {0} website trace item(s){1}. Saved passwords and bookmarks were kept.	{0} trace(s) de sites effacée(s){1}. Les mots de passe enregistrés et les favoris ont été gardés.
Erases history, cookies and site data in every browser; passwords and bookmarks stay; signs you out	Efface l’historique, les témoins (cookies) et les données des sites dans tous les navigateurs ; les mots de passe et favoris restent ; vous déconnecte
Erasing the USB flash drive...	Effacement de la clé USB...
Error	Erreur
Even deeper 3D: bigger shadows and thicker raised edges. Turns the 3D look on too.	Encore plus de 3D : ombres plus grandes et bords en relief plus épais. Active aussi l’effet 3D.
Every part of the image is read and tested.	Chaque partie de la sauvegarde est lue et vérifiée.
Everything	Tout
Everything DRDirect has been removed from this PC. The program will close now.	Tout ce qui vient de DRDirect a été retiré de ce PC. Le programme va se fermer.
Everything in the Recycle Bin on your fixed drives	Tout ce qui est dans la Corbeille de vos disques fixes
Everything known about the highlighted program	Tout ce qu’on sait du programme en surbrillance
Everything looks good. Nothing was changed on this PC.	Tout semble bien. Rien n’a été changé sur ce PC.
Everything on that stick will be erased.	Tout ce qui est sur cette clé sera effacé.
Everything on the USB is erased. It starts this PC only.	Tout ce qui est sur la clé USB est effacé. Elle démarre seulement ce PC.
Everything the Cleaner can switch on is already on. Nothing was changed.	Tout ce que le Cleaner peut activer est déjà actif. Rien n’a été changé.
Excel spreadsheet	Feuille de calcul Excel
Exit	Quitter
Expert	Expert
Expired	Expiré
Export	Exporter
Export the list	Exporter la liste
Export the list...	Exporter la liste...
Extended	Étendu
FILES TICKED	FICHIERS COCHÉS
FIX & PROTECT	RÉPARER ET PROTÉGER
FIXING WINDOWS	RÉPARATION DE WINDOWS
FLAC audio	Audio FLAC
FREE SPACE	ESPACE LIBRE
FREE TRY	ESSAI GRATUIT
FREES SPACE	LIBÈRE DE L’ESPACE
Fail-safe with network	Mode sans échec avec réseau
Failed	Échoué
Fallback report error:	Erreur du rapport de secours :
Feeding the hamsters that run Windows...	On nourrit les hamsters qui font tourner Windows...
File Explorer search history	Historique de recherche de l’Explorateur de fichiers
File type	Type de fichier
Files and passwords stay safe unless you tick them.	Les fichiers et mots de passe restent protégés, sauf si vous les cochez.
Filtering	Filtrage
Find duplicate files	Trouver les fichiers en double
Find duplicate files, speed and space, security, drive and memory checks, Hibernate, app updates and more.	Fichiers en double, vitesse et espace, sécurité, vérification des disques et de la mémoire, veille prolongée, mises à jour des applis et plus encore.
Find large files	Trouver les gros fichiers
Finds files that are 100% identical - same size, same SHA-256, then verified byte-for-byte - and keeps one copy of each set.	Trouve les fichiers identiques à 100 % - même taille, même SHA-256, puis vérifiés octet par octet - et garde une copie de chaque groupe.
Finished. Click to see it	Terminé. Cliquez pour le voir
Finished. Removed {0} items.	Terminé. {0} éléments retirés.
Firefox: turn AI back on	Firefox : réactiver l’IA
Firefox: turn off AI	Firefox : désactiver l’IA
Firefox: uninstall completely	Firefox : désinstaller complètement
Firewall	Pare-feu
Firewall: OFF for {0} networks.	Pare-feu : DÉSACTIVÉ pour les réseaux {0}.
Firewall: Windows did not report whether its firewall is on.	Pare-feu : Windows n’a pas indiqué si son pare-feu est actif.
Firewall: on for all networks.	Pare-feu : actif pour tous les réseaux.
Firewall: {0} is protecting this PC.	Pare-feu : {0} protège ce PC.
First the Rescue system is made on this PC. Microsoft's Windows ADK and Windows PE add-on are downloaded from Microsoft (a big download - keep the internet on). Microsoft's own installers open: follow them and accept Microsoft's licence terms there. This happens only once on this PC.	D’abord, le système de secours est créé sur ce PC. Le Windows ADK et le module Windows PE sont téléchargés depuis Microsoft (gros téléchargement - gardez Internet allumé). Les installateurs de Microsoft s’ouvrent : suivez-les et acceptez-y les termes de licence de Microsoft. Cela n’arrive qu’une fois sur ce PC.
Fix Windows	Réparer Windows
Fix Windows problems	Réparer les problèmes de Windows
Fixed	Réglé
Flash video	Vidéo Flash
Flush DNS resolver cache	Vider le cache DNS
Folder	Dossier
Folder or file	Dossier ou fichier
Follow the installer. When it has finished, this carries on by itself.	Suivez l’installateur. Quand il aura fini, ceci continuera tout seul.
Follow the steps in its own uninstaller if one opens.	Suivez les étapes de son propre programme de désinstallation s’il s’ouvre.
Font cache reset	Réinitialisation du cache des polices
Font cache reset ({0} file(s) removed). Restart Windows so every program picks up the fresh cache.	Cache des polices réinitialisé ({0} fichier(s) retiré(s)). Redémarrez Windows pour que chaque programme utilise le nouveau cache.
For a program that is already gone, broken or will not uninstall. Type its name, then review the leftovers before anything is deleted.	Pour un programme déjà parti, brisé ou qui refuse de se désinstaller. Tapez son nom, puis vérifiez les restes avant que quoi que ce soit soit supprimé.
For experts	Pour experts
Force stop now	Forcer l’arrêt maintenant
Forced	Forcé
Forced Uninstall	Désinstallation forcée
Forced uninstall...	Désinstallation forcée...
Forced uninstaller	Désinstallation forcée
Free space on {0} {1}% ({2} of {3})	Espace libre sur {0} {1} % ({2} sur {3})
Free try - pick one category, then press Scan.	Essai gratuit - choisissez une catégorie, puis appuyez sur Analyser.
Free try - this is the category you picked.	Essai gratuit - c’est la catégorie que vous avez choisie.
Free try - you picked this category already.	Essai gratuit - vous avez déjà choisi cette catégorie.
Free up memory	Libérer de la mémoire
Free up memory (Boost)	Libérer de la mémoire (Boost)
Freed about {0} of memory from {1} program(s). Nothing was closed. Free memory is now {2} of {3}.	Environ {0} de mémoire libérés de {1} programme(s). Rien n’a été fermé. La mémoire libre est maintenant de {2} sur {3}.
Freed {0} by deleting the AI model downloaded by {1}. If "turn off" is not also done for that browser, it downloads the model again.	{0} libérés en supprimant le modèle d’IA téléchargé par {1}. Si « désactiver » n’est pas fait aussi pour ce navigateur, il retélécharge le modèle.
From:  {0}	De :  {0}
From: {0}	De : {0}
Full	Complet
Full cleanup: Safe plus Windows Disk Cleanup and game launcher caches.	Nettoyage complet : Sûr, plus le Nettoyage de disque Windows et les caches des lanceurs de jeux.
Full path to program's file or folder:	Chemin complet du fichier ou du dossier du programme :
Full scan	Analyse complète
Full scan:	Analyse complète :
Full scan: never - overdue	Analyse complète : jamais - en retard
Full scan: {0} - due in {1}	Analyse complète : {0} - prévue dans {1}
Full scan: {0} - next in {1}	Analyse complète : {0} - prochaine dans {1}
Full scan: {0} - overdue by {1}	Analyse complète : {0} - en retard de {1}
GIF image	Image GIF
Game launcher caches	Caches des lanceurs de jeux
Games rebuild these by themselves	Les jeux les refont eux-mêmes
Gemini and AI Mode are now off in Chrome. Close Chrome completely and open it again.	Gemini et le mode IA sont maintenant désactivés dans Chrome. Fermez Chrome complètement et rouvrez-le.
Gemini in Gmail, AI in Zoom, Copilot in Word and Excel, and the Edge Copilot button are settings the Cleaner cannot read, so they are not listed.	Gemini dans Gmail, l’IA dans Zoom, Copilot dans Word et Excel, et le bouton Copilot d’Edge sont des réglages que le Cleaner ne peut pas lire, donc ils ne sont pas listés.
Getting Microsoft's Windows ADK. Microsoft's installer opens - follow it (keep Deployment Tools ticked).	Téléchargement du Windows ADK de Microsoft. L’installateur de Microsoft s’ouvre - suivez-le (gardez « Outils de déploiement » coché).
Getting Microsoft's Windows PE add-on. Microsoft's installer opens - follow it.	Téléchargement du module Windows PE de Microsoft. L’installateur de Microsoft s’ouvre - suivez-le.
Getting the new version of the DRDirect Uninstaller Program.	Téléchargement de la nouvelle version du programme de désinstallation DRDirect.
Gmail settings are open in the web browser. Sign in if asked, tick the Smart features boxes, then click Save changes at the bottom of the page.	Les paramètres de Gmail sont ouverts dans le navigateur. Connectez-vous si on vous le demande, cochez les cases des fonctionnalités intelligentes, puis cliquez sur Enregistrer les modifications en bas de la page.
Gmail settings are open in the web browser. Sign in if asked, untick the Smart features boxes, then click Save changes at the bottom of the page.	Les paramètres de Gmail sont ouverts dans le navigateur. Connectez-vous si on vous le demande, décochez les cases des fonctionnalités intelligentes, puis cliquez sur Enregistrer les modifications en bas de la page.
Gmail, Zoom, Word and Excel and the Edge button cannot be read from here.	Gmail, Zoom, Word, Excel et le bouton Edge ne peuvent pas être lus d’ici.
Gmail: turn Gemini back on	Gmail : réactiver Gemini
Gmail: turn off Gemini	Gmail : désactiver Gemini
Go	Aller
Go all the way up to the top of the page	Remonter tout en haut de la page
Go back	Retour
Good	Bon
Google Drive cache	Cache de Google Drive
Graphics	Graphique
Graphics shader cache	Cache des shaders graphiques
Group	Groupe
Groups	Groupes
Groups of identical files	Groupes de fichiers identiques
Guided	Guidé
HEIC photo	Photo HEIC
HEIF photo	Photo HEIF
HERE IS WHAT WILL CHANGE	VOICI CE QUI VA CHANGER
HISTORY & UNDO	HISTORIQUE ET ANNULATION
Hardware	Matériel
Health	Santé
Health check	Vérification de santé
Healthy	En bonne santé
Help me write	Aide-moi à écrire
Here is what will change. Nothing has run yet.	Voici ce qui va changer. Rien n’a encore été fait.
Hibernate	Veille prolongée
Hibernate and Fast Startup are back on.	La veille prolongée et le démarrage rapide sont réactivés.
Hibernate and Fast Startup are off and the hibernation file was removed. Sleep still works. Use "Turn Hibernate back on" to undo this.	La veille prolongée et le démarrage rapide sont désactivés et le fichier de veille prolongée a été retiré. La mise en veille fonctionne toujours. Utilisez « Réactiver la veille prolongée » pour annuler.
Hibernate is already off on this PC	La veille prolongée est déjà désactivée sur ce PC
Hibernate saves your session to a file on C: so Windows can start fast. Turn it off to free several GB, or back on again. Pick one: they undo each other.	La veille prolongée enregistre votre session dans un fichier sur C: pour que Windows démarre vite. Désactivez-la pour libérer plusieurs Go, ou réactivez-la. Choisissez l’un des deux : ils s’annulent.
Hibernate was NOT turned on. It needs about {0} free on {1}, and only {2} is free. Use Sleep instead (Start, Power, Sleep): it needs no disk space and wakes up fast.	La veille prolongée N’A PAS été activée. Il faut environ {0} de libre sur {1}, et il n’y a que {2} de libre. Utilisez plutôt la mise en veille (Démarrer, Marche/Arrêt, Mettre en veille) : elle ne prend pas d’espace disque et se réveille vite.
Hibernation file (frees several GB)	Fichier de veille prolongée (libère plusieurs Go)
Hidden Recycle Bin folders	Dossiers cachés de la Corbeille
Hide programs published by Microsoft	Masquer les programmes publiés par Microsoft
Hide published by Microsoft	Masquer ceux de Microsoft
Highlight certified uninstallers	Surligner les désinstalleurs certifiés
Highlight certified, missing and special uninstallers	Surligner les désinstalleurs certifiés, manquants et spéciaux
Highlight missing uninstallers	Surligner les désinstalleurs manquants
Highlight special uninstallers	Surligner les désinstalleurs spéciaux
History	Historique
History refresh warning: {0}	Avertissement de mise à jour de l’historique : {0}
History, icons and autofill only - nothing is deleted	Historique, icônes et saisie automatique seulement - rien n’est supprimé
Hitting it with a very small hammer...	Petit coup de marteau, tout doucement...
Home	Accueil
Hosts file blocks {0} site(s). That is normal if you or a blocker added them.	Le fichier hosts bloque {0} site(s). C’est normal si vous ou un bloqueur les avez ajoutés.
Hosts file sends a site somewhere else: {0}	Le fichier hosts envoie un site ailleurs : {0}
Hosts file: no redirects to other addresses.	Fichier hosts : aucune redirection vers d’autres adresses.
I clear the junk, fix what is broken and give your PC a good tune-up, and I really am trying to make it last longer. I am not perfect, you know, but I am doing my best to keep it alive. But sometimes I have to say what nobody wants to hear: an old PC can only do so much.	Je vide les déchets, je répare ce qui est brisé et je donne une bonne mise au point à votre PC, et j’essaie vraiment de le faire durer plus longtemps. Je ne suis pas parfait, vous savez, mais je fais de mon mieux pour le garder en vie. Mais parfois je dois dire ce que personne ne veut entendre : un vieux PC a ses limites.
I have looked at these files and agree to remove the ticked duplicates	J’ai regardé ces fichiers et j’accepte de retirer les doublons cochés
I reviewed this plan and approve the selected changes.	J’ai lu ce plan et j’approuve les changements choisis.
I will restart myself, when I am ready	Je redémarrerai moi-même, quand je serai prêt
Icon cache	Cache des icônes
If it did not do the job, or you want your PC spotless, use DRDirect PC Cleaner for a deeper clean-up.	Si cela n’a pas suffi, ou si vous voulez un PC impeccable, utilisez DRDirect Nettoyeur PC pour un nettoyage plus profond.
If the Copilot button still shows on the toolbar, open Edge Settings, search for "Copilot" and switch the button off.	Si le bouton Copilot apparaît encore dans la barre d’outils, ouvrez les Paramètres d’Edge, cherchez « Copilot » et désactivez le bouton.
If you have not done a full scan for a while, please do one. A full scan reads every file, so it is a long scan. You can keep using the PC while it runs, but it may feel slower. Only tick it if you are ready to wait.	Si vous n’avez pas fait d’analyse complète depuis un moment, faites-en une. Une analyse complète lit chaque fichier, donc elle est longue. Vous pouvez continuer à utiliser le PC pendant ce temps, mais il peut sembler plus lent. Cochez-la seulement si vous êtes prêt à attendre.
If you press No, the red and blue lights stay on until the scan is done.	Si vous appuyez sur Non, les lumières rouge et bleue restent allumées jusqu’à ce que l’analyse soit faite.
Ignore files smaller than	Ignorer les fichiers de moins de
Image file:      {0}	Fichier :        {0}
Image:  {0}	Sauvegarde :  {0}
Imaging	Sauvegarde en cours
Improve inking and typing	Améliorer l’écriture manuscrite et la saisie
In 10 minutes after it finishes	10 minutes après la fin
In 5 minutes after it finishes	5 minutes après la fin
In it: accept the licence, choose USB flash drive, then pick your USB stick of 8 GB or more.	Dedans : acceptez la licence, choisissez « Disque mémoire flash USB », puis votre clé USB de 8 Go ou plus.
In use now: {0} of {1} ({2}%).	Utilisé maintenant : {0} sur {1} ({2} %).
Include OneDrive / Google Drive / iCloud files	Inclure les fichiers OneDrive / Google Drive / iCloud
Include cloud files from	Inclure les fichiers infonuagiques de
Include subfolders	Inclure les sous-dossiers
Included with a full code. The free try covers the Safe scan.	Inclus avec un code complet. L’essai gratuit couvre l’analyse Sûre.
Info	Info
Information	Information
Inking & typing personalization	Personnalisation de l’écriture manuscrite et de la saisie
Install Date	Date d’installation
Install a program (with tracking)...	Installer un programme (avec suivi)...
Install date	Date d’installation
Install folder	Dossier d’installation
Install it now? The Cleaner downloads Microsoft's own installer (about 20 MB) from aka.ms/getwinget, installs it, then continues.	L’installer maintenant ? Le Cleaner télécharge l’installateur de Microsoft (environ 20 Mo) depuis aka.ms/getwinget, l’installe, puis continue.
Install records (*.txt)|*.txt	Relevés d’installation (*.txt)|*.txt
Install these from Settings, Windows Update, Advanced options, Optional updates. This app does not install them.	Installez-les depuis Paramètres, Windows Update, Options avancées, Mises à jour facultatives. Cette appli ne les installe pas.
Install with tracking	Installer avec suivi
Installed	Installé
Installed (with warnings)	Installé (avec avertissements)
Installed in the last 30 days (check you recognise them):	Installés dans les 30 derniers jours (vérifiez que vous les reconnaissez) :
Installed memory	Mémoire installée
Installed on	Installé le
Installer	Installateur
Installing the update	Installation de la mise à jour
Installing winget from Microsoft in a console window. It then runs the update by itself.	Installation de winget depuis Microsoft dans une fenêtre de console. Il lance ensuite la mise à jour tout seul.
Installing winget...	Installation de winget...
Installs a program and records everything it adds, so it can be fully removed later.	Installe un programme et note tout ce qu’il ajoute, pour pouvoir le retirer complètement plus tard.
Installs the Recall feature in Windows again. Takes effect after a restart.	Réinstalle la fonction Recall dans Windows. S’applique après un redémarrage.
Invert the ticks	Inverser les coches
It also installs PowerShell 7 and Windows Terminal if this PC does not have them.	Il installe aussi PowerShell 7 et Windows Terminal si ce PC ne les a pas.
It cannot be undone.	Cela ne peut pas être annulé.
It cannot be undone. Files, programs, passwords and logins are not touched.	Cela ne peut pas être annulé. Les fichiers, programmes, mots de passe et connexions ne sont pas touchés.
It did not finish: {0}	Cela n’a pas pu se terminer : {0}
It erases every trace of the websites you have visited, in every browser, and wipes the free space so nothing can be recovered.	Cela efface toute trace des sites que vous avez visités, dans tous les navigateurs, et nettoie l’espace libre pour que rien ne puisse être récupéré.
It happens to every PC, and to all of us. As we get older, we get slower too. We all take longer to get going in the morning, we all forget things for no reason, and we all groan when someone asks too much at once.	Ça arrive à tous les PC, et à nous tous. En vieillissant, on ralentit aussi. On met tous plus de temps à démarrer le matin, on oublie tous des choses sans raison, et on râle tous quand on nous en demande trop à la fois.
It is done.	C’est fait.
It is installed, and has its own activation code. Open it now to enter that code?	Il est installé et a son propre code d’activation. L’ouvrir maintenant pour entrer ce code ?
It needs a {0} ISO file on this PC. Microsoft's Media Creation Tool can make one: choose ISO file in it.	Il faut un fichier ISO de {0} sur ce PC. L’outil de création de média de Microsoft peut en faire un : choisissez « Fichier ISO » dedans.
It passed last time. A week has gone by, so it is time to check again.	Tout allait bien la dernière fois. Une semaine a passé, il est temps de revérifier.
It ran for {0} before it stopped.	Cela a tourné {0} avant de s’arrêter.
It will show "Managed by your organization" - that is what keeps the AI off. "Turn back on" removes it.	Il affichera « Géré par votre organisation » - c’est ce qui garde l’IA désactivée. « Réactiver » l’enlève.
Item path	Chemin de l’élément
Items	Éléments
Its leftovers are still looked for next.	Ses restes seront quand même recherchés ensuite.
Its logs in {0}	Ses journaux dans {0}
Its settings, logs and the DRDirect Uninstaller in {0}	Ses réglages, journaux et le désinstalleur DRDirect dans {0}
Its uninstaller is missing ({0}). Use the Forced uninstaller to remove what is left of it.	Son programme de désinstallation est introuvable ({0}). Utilisez la désinstallation forcée pour retirer ce qui en reste.
JPEG photo	Photo JPEG
Jump lists and recent items	Listes de raccourcis et éléments récents
KEEP APPS CURRENT	GARDER LES APPLIS À JOUR
KEEP THIS ONE	GARDER CELUI-CI
Keep it somewhere safe. If you lose it or it breaks, come back here and make a new one.	Gardez-la en lieu sûr. Si vous la perdez ou si elle brise, revenez ici en créer une nouvelle.
Keep the 'DRDirect Uninstaller' folder in the same folder as the Cleaner, then try again.	Gardez le dossier « DRDirect Uninstaller » dans le même dossier que le Cleaner, puis réessayez.
Kind	Type
Known unwanted program installed: {0}	Programme indésirable connu installé : {0}
LAST CLEAN	DERNIER MÉNAGE
LONG CLEAN-UP	NETTOYAGE LONG
LONG REPAIR	RÉPARATION LONGUE
LONG SCAN	ANALYSE LONGUE
LONG TEST	TEST LONG
Last checked {0}	Dernière vérification : {0}
Last checked {0}. It needs to be checked again. Click to check.	Dernière vérification : {0}. Il faut revérifier. Cliquez pour vérifier.
Last checked {0}. It was fine. A week has gone by, so it is time to check again.	Dernière vérification : {0}. Tout allait bien. Une semaine a passé, il est temps de revérifier.
Last checked {0}: all good. You can check again any time.	Dernière vérification {0} : tout va bien. Vous pouvez revérifier à tout moment.
Last checked {0}: something needs attention. Click to check again.	Dernière vérification {0} : quelque chose demande votre attention. Cliquez pour revérifier.
Last done: {0}	Dernière fois : {0}
Last time these took	La dernière fois, cela a pris
Last time took	La dernière fois
Last time took ...	La dernière fois ...
Left behind by an earlier Windows Update fix	Laissé par une ancienne réparation de Windows Update
Left unticked on purpose. Before you tick it yourself on the Cleanup page, make sure you know all your email addresses and passwords, and keep them in a safe place. You may have to sign in again.	Laissé décoché exprès. Avant de le cocher vous-même dans la page Nettoyage, assurez-vous de connaître toutes vos adresses courriel et vos mots de passe, et gardez-les en lieu sûr. Vous devrez peut-être vous reconnecter.
Leftover removal	Retrait des restes
Legend	Légende
Leo AI is now off in Brave. Close Brave completely and open it again.	Leo AI est maintenant désactivé dans Brave. Fermez Brave complètement et rouvrez-le.
Life left: about {0}%	Vie restante : environ {0} %
Life left: not measured for spinning hard drives. Health status and error counts below are what matter.	Vie restante : non mesurée pour les disques durs à plateaux. L’état de santé et le nombre d’erreurs ci-dessous sont ce qui compte.
Life left: this drive does not report it.	Vie restante : ce disque ne l’indique pas.
List of files and/or registry keys left after uninstallation	Liste des fichiers et clés de registre restés après la désinstallation
List view settings	Réglages de l’affichage en liste
Listing available updates in a console window. Nothing is installed.	Liste des mises à jour disponibles dans une fenêtre de console. Rien n’est installé.
Listing files...	Liste des fichiers...
Listing files... {0} found	Liste des fichiers... {0} trouvés
Lists the 25 biggest files (over 100 MB) in your user folders so you can decide what to remove. Only looks - nothing is deleted.	Liste les 25 plus gros fichiers (plus de 100 Mo) de vos dossiers personnels pour que vous décidiez quoi retirer. Regarde seulement - rien n’est supprimé.
Lists the folders, programs and file types Microsoft Defender skips, and points out any that look risky. Nothing is removed - exclusions you added on purpose always stay.	Liste les dossiers, programmes et types de fichiers que Microsoft Defender ignore, et signale ceux qui semblent risqués. Rien n’est retiré - les exclusions ajoutées exprès restent toujours.
Lists the programs that start with Windows so you can see what slows sign-in. Only looks - nothing is changed.	Liste les programmes qui démarrent avec Windows pour voir ce qui ralentit l’ouverture de session. Regarde seulement - rien n’est changé.
Loading the list:	Chargement de la liste :
Logs	Journaux
Long	Long
Long-running Windows commands finish before the next task begins.	Les longues commandes Windows se terminent avant que la tâche suivante commence.
Look again	Regarder de nouveau
Look again, for example after fixing something. Nothing is changed.	Regarder de nouveau, par exemple après avoir réglé quelque chose. Rien n’est changé.
Look at what the Cleaner did before.	Voir ce que le Cleaner a fait avant.
Look for	Rechercher
Look for a newer version of the Cleaner	Chercher une version plus récente du Cleaner
Look for a newer version of the Cleaner.	Chercher une version plus récente du Cleaner.
Look for leftovers in all Windows accounts	Chercher des restes dans tous les comptes Windows
Looking at the drive...	Examen du disque...
Looking for Windows updates...	Recherche des mises à jour Windows...
Looking for leftovers	Recherche des restes
Looking for what was left behind. Please wait...	Recherche de ce qui est resté. Veuillez patienter...
Looking through your files.	Examen de vos fichiers.
Looks for PHP on this PC (XAMPP, WAMP, Laragon and similar) and tells you if it is open to the PHP2Shell flaw that is being attacked right now. Only looks - nothing is changed.	Cherche PHP sur ce PC (XAMPP, WAMP, Laragon et autres) et vous dit s’il est exposé à la faille PHP2Shell, attaquée en ce moment. Regarde seulement - rien n’est changé.
Looks for signs of a failing power supply or a PC that runs too hot: unexpected shutdowns, hardware errors, temperature and heat slowdowns in the last 30 days. Heat is also a common cause of lag in games. It can only point to a likely cause, such as dust or a tired power supply. Nothing is changed.	Cherche des signes d’alimentation défaillante ou d’un PC qui chauffe trop : arrêts inattendus, erreurs matérielles, température et ralentissements dus à la chaleur dans les 30 derniers jours. La chaleur est aussi une cause fréquente de ralentissement dans les jeux. Il ne peut qu’indiquer une cause probable, comme la poussière ou une alimentation fatiguée. Rien n’est changé.
Looks for signs of a failing power supply, dust or a PC that runs too hot	Cherche des signes d’alimentation défaillante, de poussière ou d’un PC qui chauffe trop
Looks for signs of spyware and adware and shows a list. Nothing is ever changed or removed, because some of these can be normal on your PC.	Cherche des signes de logiciels espions et publicitaires et en montre la liste. Rien n’est jamais changé ni retiré, car certains peuvent être normaux sur votre PC.
Lost it or broken later? Come back here and make a new one.	Perdue ou brisée plus tard ? Revenez ici en créer une nouvelle.
Lost it or broken? Make a new one here, any time.	Perdue ou brisée ? Créez-en une nouvelle ici, à tout moment.
MAX  -  fastest (bigger file)	MAX  -  le plus rapide (fichier plus gros)
MEDIUM SCAN	ANALYSE MOYENNE
MEGA cache	Cache de MEGA
MIDI music	Musique MIDI
MKV video	Vidéo MKV
MPEG video	Vidéo MPEG
MS Tools	Outils MS
Made a mistake? Click "Undo last removal" within {0} hours to put everything back.	Une erreur ? Cliquez sur « Annuler le dernier retrait » dans les {0} heures pour tout remettre en place.
Maintenance complete	Entretien terminé
Maintenance finished with warnings	Entretien terminé avec des avertissements
Maintenance finished, but the report could not be saved: {0}	Entretien terminé, mais le rapport n’a pas pu être enregistré : {0}
Maintenance finished. No report path was returned.	Entretien terminé. Aucun chemin de rapport n’a été retourné.
Maintenance progress	Progression de l’entretien
Make a Windows 11 install USB?	Créer une clé USB d’installation de Windows 11 ?
Make and model	Marque et modèle
Make my PC cleaner	Nettoyer mon PC
Makes a USB stick that can start this PC even when Windows will not start, so you can still copy, save or put back your drive.	Crée une clé USB qui peut démarrer ce PC même quand Windows ne démarre plus, pour pouvoir quand même copier, sauvegarder ou restaurer votre disque.
Makes a Windows 11 install USB with Microsoft's own Media Creation Tool. Needs a USB stick of at least 8 GB. Everything on that stick is erased.	Crée une clé USB d’installation de Windows 11 avec l’outil de création de média de Microsoft. Il faut une clé USB d’au moins 8 Go. Tout ce qui est sur cette clé est effacé.
Makes an exact copy of one drive on another drive: Windows, programs and files. Only the used parts are copied, so it is fast.	Fait une copie exacte d’un disque sur un autre : Windows, programmes et fichiers. Seules les parties utilisées sont copiées, donc c’est rapide.
Makes sure a backup file is complete and not damaged. Nothing is changed.	Vérifie qu’un fichier de sauvegarde est complet et non endommagé. Rien n’est changé.
Making a Rescue USB ERASES the USB stick you pick. Everything on it now (files, photos, documents) will be deleted and cannot be brought back.	Créer une clé USB de secours EFFACE la clé choisie. Tout ce qui s’y trouve (fichiers, photos, documents) sera supprimé et ne pourra pas être récupéré.
Making a Windows restore point first, so this can be undone...	Création d’un point de restauration Windows d’abord, pour pouvoir annuler...
Making the Rescue system failed (DISM code {0}). Nothing was changed on the USB.	La création du système de secours a échoué (code DISM {0}). Rien n’a été changé sur la clé USB.
Making the Rescue system failed (copype). Nothing was changed on the USB.	La création du système de secours a échoué (copype). Rien n’a été changé sur la clé USB.
Making the Rescue system: adding the DRDirect Rescue app...	Création du système de secours : ajout de l’appli de secours DRDirect...
Making the Rescue system: adding {0}...	Création du système de secours : ajout de {0}...
Making the Rescue system: saving it...	Création du système de secours : enregistrement...
Making the Rescue system: the base...	Création du système de secours : la base...
Manage large files	Gérer les gros fichiers
Managed by your organization	Géré par votre organisation
Manufacturer	Fabricant
Many startup programs can slow sign-in.	Beaucoup de programmes au démarrage peuvent ralentir l’ouverture de session.
Max 3D	3D maximum
Medium	Moyen
Memory	Mémoire
Memory (RAM): NO PROBLEMS FOUND	Mémoire (RAM) : AUCUN PROBLÈME TROUVÉ
Memory (RAM): PROBLEM FOUND	Mémoire (RAM) : PROBLÈME TROUVÉ
Memory (RAM): SERIOUS PROBLEM	Mémoire (RAM) : PROBLÈME GRAVE
Memory dump files	Fichiers de vidage de mémoire
Memory in use: {0}% ({1} free of {2})	Mémoire utilisée : {0} % ({1} libres sur {2})
Memory is almost full. Close programs you are not using, or use "Free up memory (Boost)".	La mémoire est presque pleine. Fermez les programmes que vous n’utilisez pas, ou utilisez « Libérer de la mémoire (Boost) ».
Memory is nearly full. Run "Free up memory" or close programs you are not using.	La mémoire est presque pleine. Lancez « Libérer de la mémoire » ou fermez les programmes que vous n’utilisez pas.
Memory stick	Barrette de mémoire
Memory test	Test de la mémoire
Memory test (Windows Memory Diagnostic)	Test de la mémoire (Diagnostic de mémoire Windows)
Menu error:	Erreur de menu :
Message	Message
Microsoft 365 Copilot app	Appli Microsoft 365 Copilot
Microsoft 365 Copilot app: uninstall completely	Appli Microsoft 365 Copilot : désinstaller complètement
Microsoft Defender is not available on this PC, so there are no Defender exclusions to check.	Microsoft Defender n’est pas disponible sur ce PC, donc il n’y a aucune exclusion de Defender à vérifier.
Microsoft Defender real-time protection	Protection en temps réel de Microsoft Defender
Microsoft Store cache	Cache du Microsoft Store
Microsoft has no newer drivers for this PC.	Microsoft n’a pas de pilotes plus récents pour ce PC.
Microsoft's Media Creation Tool could not be downloaded.	L’outil de création de média de Microsoft n’a pas pu être téléchargé.
Microsoft's Media Creation Tool could not be opened: {0}	L’outil de création de média de Microsoft n’a pas pu être ouvert : {0}
Microsoft's Media Creation Tool is opening (click Yes if Windows asks).	L’outil de création de média de Microsoft s’ouvre (cliquez sur Oui si Windows le demande).
Microsoft's Media Creation Tool is still downloading. It opens by itself when it is ready.	L’outil de création de média de Microsoft est encore en téléchargement. Il s’ouvrira tout seul quand il sera prêt.
Microsoft's Media Creation Tool only makes Windows 11 USBs for 64-bit Intel and AMD PCs, and this PC is not one.	L’outil de création de média de Microsoft ne crée des clés USB Windows 11 que pour les PC Intel et AMD 64 bits, et ce PC n’en est pas un.
Microsoft's Media Creation Tool will be downloaded from Microsoft and opened. In it:	L’outil de création de média sera téléchargé depuis Microsoft et ouvert. Dedans :
Microsoft's Windows ADK (Deployment Tools) was not installed, so the Rescue system could not be made. Nothing was changed on the USB.	Le Windows ADK de Microsoft (Outils de déploiement) n’a pas été installé, donc le système de secours n’a pas pu être créé. Rien n’a été changé sur la clé USB.
Microsoft's Windows PE add-on was not installed, so the Rescue system could not be made. Nothing was changed on the USB.	Le module Windows PE de Microsoft n’a pas été installé, donc le système de secours n’a pas pu être créé. Rien n’a été changé sur la clé USB.
Microsoft's licence terms for the updates are accepted, the same as Windows Update in Settings does.	Les termes de licence de Microsoft pour les mises à jour sont acceptés, comme le fait Windows Update dans Paramètres.
Microsoft's tool then downloads Windows, so it needs the internet.	L’outil de Microsoft télécharge ensuite Windows, donc il faut Internet.
Missing	Manquant
Missing control {0}	Contrôle manquant {0}
Missing uninstaller	Désinstalleur manquant
Model	Modèle
Model: unknown - this dock does not let Windows ask the drive inside its make and model.	Modèle : inconnu - cette station d’accueil ne laisse pas Windows demander au disque sa marque et son modèle.
More above	Plus haut
More below	Plus bas
More info - click here	Plus d’infos - cliquez ici
More options: choose how deep to clean, and see recent changes	Plus d’options : choisissez la profondeur du nettoyage et voyez les changements récents
More than one USB flash drive is plugged in. Pick the one to use.	Plus d’une clé USB est branchée. Choisissez celle à utiliser.
More tools below	Plus d’outils plus bas
Motherboard	Carte mère
Motherboard and BIOS	Carte mère et BIOS
Motherboard drivers	Pilotes de la carte mère
Move ticked duplicates to Recycle Bin	Mettre les doublons cochés dans la Corbeille
Moved to Recycle Bin	Mis dans la Corbeille
Moved {0} duplicates to the Recycle Bin, freeing {1}{2}	{0} doublons mis dans la Corbeille, {1} libérés{2}
Music	Musique
Music & audio	Musique et audio
My Games	Mes jeux
My goal is simple: to make Windows run better on every PC.	Mon but est simple : faire mieux fonctionner Windows sur chaque PC.
NEEDS UPDATE	MISE À JOUR NÉCESSAIRE
NEW RESCUE USB	NOUVELLE CLÉ USB DE SECOURS
NEW UPDATE	NOUVELLE MISE À JOUR
NO PROBLEMS FOUND	AUCUN PROBLÈME TROUVÉ
NO PROBLEMS FOUND: every PHP install found has the fix. Nothing was changed.	AUCUN PROBLÈME TROUVÉ : chaque installation de PHP trouvée a le correctif. Rien n’a été changé.
NO PROBLEMS REPORTED	AUCUN PROBLÈME SIGNALÉ
NVMe SSD speed	Vitesse du SSD NVMe
Name	Nom
Network	Réseau
Network reset	Réinitialisation du réseau
New update	Nouvelle mise à jour
Next	Suivant
Nikon RAW photo	Photo RAW Nikon
No	Non
No AI models on this PC	Aucun modèle d’IA sur ce PC
No AI that the Cleaner can switch off is still on.	Aucune IA que le Cleaner peut désactiver n’est encore active.
No AI that the Cleaner can switch off was found. Nothing was changed.	Aucune IA que le Cleaner peut désactiver n’a été trouvée. Rien n’a été changé.
No GPT partition table was found.	Aucune table de partitions GPT n’a été trouvée.
No NTFS partition was found on the source drive to make smaller.	Aucune partition NTFS à réduire n’a été trouvée sur le disque source.
No PC lock key.	Aucune clé de verrouillage du PC.
No PHP was found on this PC, so the PHP security flaw (PHP2Shell) cannot be used against it. Nothing was changed.	Aucun PHP n’a été trouvé sur ce PC, donc la faille de sécurité PHP (PHP2Shell) ne peut pas être utilisée contre lui. Rien n’a été changé.
No Steam or Epic launcher caches were found on this PC.	Aucun cache de lanceur Steam ou Epic n’a été trouvé sur ce PC.
No USB stick was found.	Aucune clé USB n’a été trouvée.
No additional tasks were started.	Aucune autre tâche n’a été lancée.
No component store corruption detected	Aucune corruption du magasin de composants détectée
No developer tool caches were found on this PC.	Aucun cache d’outils de développement n’a été trouvé sur ce PC.
No downloaded AI models were found. Nothing was deleted.	Aucun modèle d’IA téléchargé n’a été trouvé. Rien n’a été supprimé.
No drives reported health information. This can happen with some USB and RAID controllers. Nothing was changed.	Aucun disque n’a donné d’information de santé. Cela peut arriver avec certains contrôleurs USB et RAID. Rien n’a été changé.
No duplicates found	Aucun doublon trouvé
No exact duplicates found.	Aucun doublon exact trouvé.
No files over 100 MB were found in your user folders. Nothing was changed.	Aucun fichier de plus de 100 Mo n’a été trouvé dans vos dossiers personnels. Rien n’a été changé.
No font cache folder was found. Nothing was changed.	Aucun dossier de cache des polices n’a été trouvé. Rien n’a été changé.
No graphics shader caches were found on this PC.	Aucun cache de shaders graphiques n’a été trouvé sur ce PC.
No maintenance reports yet.	Aucun rapport d’entretien pour l’instant.
No memory for the copy buffer.	Pas assez de mémoire pour la copie.
No other drive to save on.	Aucun autre disque où enregistrer.
No overheating, no sudden shut-offs, no hardware problems, no programs crashing again and again, and no failed Windows updates in the last 30 days. Nothing to worry about.	Aucune surchauffe, aucun arrêt soudain, aucun problème matériel, aucun programme qui plante à répétition et aucune mise à jour Windows échouée dans les 30 derniers jours. Rien d’inquiétant.
No path given.	Aucun chemin donné.
No problems found. Nothing was changed on this PC.	Aucun problème trouvé. Rien n’a été changé sur ce PC.
No programs are set to start with Windows from the usual places. Nothing was changed.	Aucun programme n’est réglé pour démarrer avec Windows aux endroits habituels. Rien n’a été changé.
No restore point was saved (System Restore may be off). The Cleaner keeps its own backups of the settings it changes.	Aucun point de restauration n’a été créé (la Restauration du système est peut-être désactivée). Le Cleaner garde ses propres copies des réglages qu’il change.
No restore point:	Pas de point de restauration :
No scan yet	Aucune analyse encore
No steps are available on this PC.	Aucune étape n’est disponible sur ce PC.
No subfolders in here.	Aucun sous-dossier ici.
No supported web browser was found. Nothing was changed.	Aucun navigateur pris en charge n’a été trouvé. Rien n’a été changé.
No task events were returned.	Aucun événement de tâche n’a été retourné.
No: a normal backup (it can only go back onto a drive as big as this one).	Non : une sauvegarde normale (elle ne peut être remise que sur un disque aussi grand que celui-ci).
None	Aucun
None of these are installed on this PC. Install the app for a service and sign in - signing in on its website is not enough.	Aucun n’est installé sur ce PC. Installez l’application d’un service et connectez-vous - se connecter sur son site Web ne suffit pas.
Normal	Normal
Not a full path:	Pas un chemin complet :
Not checked	Non vérifié
Not checked yet	Pas encore vérifié
Not checked yet. Click to check.	Pas encore vérifié. Cliquez pour vérifier.
Not done	Pas fait
Not done yet	Pas encore fait
Not enough room on the USB for Windows: it needs {0} GB and has {1} GB. Use a USB of 16 GB or more.	Pas assez de place sur la clé USB pour Windows : il faut {0} Go et elle a {1} Go. Utilisez une clé de 16 Go ou plus.
Not included with this licence. Contact DRDirect for a code.	Non inclus avec cette licence. Contactez DRDirect pour un code.
Not installed on this PC:	Pas installé sur ce PC :
Not installed.	Non installé.
Not registered with Windows	Non enregistré dans Windows
Not removed, backup failed:	Pas retiré, la sauvegarde a échoué :
Not reported	Non indiqué
Not signed	Non signé
Not timed yet	Pas encore chronométré
Not timed yet - press here	Pas encore chronométré - appuyez ici
Not timed yet on this PC - the exact time shows after the first run.	Pas encore chronométré sur ce PC - la durée exacte s’affiche après la première fois.
Not verified	Non vérifié
Not yet	Pas encore
Notepad	Bloc-notes
Notepad already opens empty	Le Bloc-notes s’ouvre déjà vide
Notepad brings back old notes when it opens	Le Bloc-notes rouvre les anciennes notes à l’ouverture
Notepad is not set up on this PC	Le Bloc-notes n’est pas installé sur ce PC
Notepad is not set up on this PC. Nothing to change.	Le Bloc-notes n’est pas installé sur ce PC. Rien à changer.
Notepad opens empty	Le Bloc-notes s’ouvre vide
Notepad will bring back your last notes when it opens.	Le Bloc-notes rouvrira vos dernières notes à l’ouverture.
Nothing from "{0}" is left on this PC.	Il ne reste rien de « {0} » sur ce PC.
Nothing has been run on this PC yet. Analysis and cleanup results will be listed here.	Rien n’a encore été fait sur ce PC. Les résultats d’analyse et de nettoyage s’afficheront ici.
Nothing has moved for {0} min. The drive is not answering - it may have damaged areas, or a USB drive may have been unplugged.	Rien n’a bougé depuis {0} min. Le disque ne répond pas - il a peut-être des zones endommagées, ou un disque USB a été débranché.
Nothing has run yet.	Rien n’a encore été fait.
Nothing in that folder is an exact copy of anything else. Try a bigger folder, or lower the size filter.	Rien dans ce dossier n’est une copie exacte d’autre chose. Essayez un plus grand dossier, ou baissez le filtre de taille.
Nothing is ever deleted without your say-so	Rien n’est jamais supprimé sans votre accord
Nothing reported	Rien à signaler
Nothing suspicious was found. Nothing was changed. This sweep looks for signs of spyware and adware; keep using the Defender scans too.	Rien de suspect n’a été trouvé. Rien n’a été changé. Cette recherche cherche des signes de logiciels espions et publicitaires ; continuez aussi à faire les analyses Defender.
Nothing was changed on this PC.	Rien n’a été changé sur ce PC.
Nothing was changed on this PC. Copy anything you cannot lose to another drive before doing anything else.	Rien n’a été changé sur ce PC. Copiez sur un autre disque tout ce que vous ne pouvez pas perdre avant de faire quoi que ce soit d’autre.
Nothing was changed or removed. Some of these can be normal, so check each one yourself. If you do not recognise a program, remove it with the DRDirect Uninstaller, then run a Defender full scan.	Rien n’a été changé ni retiré. Certains peuvent être normaux, alors vérifiez chacun vous-même. Si vous ne reconnaissez pas un programme, retirez-le avec le désinstalleur DRDirect, puis faites une analyse complète Defender.
Nothing was changed.	Rien n’a été changé.
Nothing was changed. Open Microsoft's Windows 11 download page instead?	Rien n’a été changé. Ouvrir plutôt la page de téléchargement de Windows 11 de Microsoft ?
Nothing was removed.	Rien n’a été retiré.
OGG audio	Audio OGG
OGG video	Vidéo OGG
ONLY LOOKS	REGARDE SEULEMENT
OPENS A WINDOW - YOU FINISH IT	OUVRE UNE FENÊTRE - VOUS TERMINEZ
ORDERED PRESETS	PRÉRÉGLAGES DANS L’ORDRE
Off	Désactivé
Off by default. Online-only files are not kept on this PC, so ticking this downloads every one from {0} to compare it.	Désactivé par défaut. Les fichiers en ligne seulement ne sont pas gardés sur ce PC; cocher ceci les télécharge tous depuis {0} pour les comparer.
Old	Vieux
Old Windows Update backup folders	Anciens dossiers de sauvegarde de Windows Update
Old Windows copy; you cannot go back afterwards	Ancienne copie de Windows ; impossible de revenir en arrière ensuite
Old restore points	Anciens points de restauration
On	Activé
On your main drive	Sur votre disque principal
One click picks every "Turn off", "Remove" and "Delete" below that the Cleaner can do by itself. Claude is always left alone. Gmail, Word and the Edge button each open their own page, so pick those one by one. Nothing runs until you review and confirm.	Un clic choisit chaque « Désactiver », « Retirer » et « Supprimer » ci-dessous que le Cleaner peut faire lui-même. Claude n’est jamais touché. Gmail, Word et le bouton Edge ouvrent chacun leur propre page, alors choisissez-les un par un. Rien ne se fait avant que vous ayez vérifié et confirmé.
One click. We only do the safe things, and we ask you before anything starts.	Un clic. On fait seulement ce qui est sûr, et on vous demande avant de commencer.
One copy is always kept.	Une copie est toujours gardée.
One copy of every file is always kept. Removed duplicates go to the Recycle Bin, so nothing is deleted permanently. Windows system folders, program folders, and hard links are skipped.	Une copie de chaque fichier est toujours gardée. Les doublons retirés vont dans la Corbeille, donc rien n’est supprimé définitivement. Les dossiers système de Windows, les dossiers de programmes et les liens physiques sont ignorés.
One copy of every file is kept - the green KEEP row is never touched.	Une copie de chaque fichier est gardée - la ligne verte GARDER n’est jamais touchée.
One quick summary of memory use, free disk space, how long Windows has been running, startup programs and any restart waiting. Nothing is changed.	Un résumé rapide de la mémoire utilisée, de l’espace disque libre, du temps depuis le démarrage de Windows, des programmes au démarrage et de tout redémarrage en attente. Rien n’est changé.
OneDrive cache	Cache de OneDrive
Only files that are 100% identical.	Seulement les fichiers 100 % identiques.
Only looks - nothing is changed. Click Check now and the AI still switched on or installed is listed right here - handy after a Windows or browser update brings something back.	Regarde seulement - rien n’est changé. Cliquez sur Vérifier maintenant et l’IA encore active ou installée s’affiche ici - pratique quand une mise à jour de Windows ou d’un navigateur ramène quelque chose.
Only the data is copied, about {0}. Nothing blank is copied.	Seules les données sont copiées, environ {0}. Rien de vide n’est copié.
Only the used parts are read (about {0} of {1}).{2}	Seules les parties utilisées sont lues (environ {0} sur {1}).{2}
Only these selected operations will run, in the order shown.	Seules ces opérations choisies seront faites, dans l’ordre affiché.
Only useful for diagnosing a specific past crash	Utile seulement pour diagnostiquer un plantage passé précis
Only {0} is free. Windows needs room to breathe: a drive this full runs slower, and updates and saving files can fail. Please clean it out soon.	Il ne reste que {0} de libre. Windows a besoin d’espace pour respirer : un disque aussi plein ralentit, et les mises à jour et l’enregistrement de fichiers peuvent échouer. Faites-y du ménage bientôt.
Onto:    {0}	Vers :    {0}
Onto:  {0}	Vers :  {0}
Open	Ouvrir
Open Clean my PC now?	Ouvrir Nettoyer mon PC maintenant ?
Open Clone & Backup: SmartCopy, Secure, Restore and Rescue USB	Ouvrir Copie et sauvegarde : SmartCopy, Secure, Restauration et clé USB de secours
Open DRDirect PC Cleaner	Ouvrir DRDirect Nettoyeur PC
Open DRDirect PC Cleaner from its shortcut instead. Don't have it? Contact DRDirect.	Ouvrez plutôt DRDirect Nettoyeur PC depuis son raccourci. Vous ne l’avez pas ? Contactez DRDirect.
Open Duplicate Finder	Ouvrir le Duplicate Finder
Open Edge, click the profile picture at the top left and sign in.	Ouvrez Edge, cliquez sur la photo de profil en haut à gauche et connectez-vous.
Open Firefox, click the account button at the top right and sign in to a Mozilla account.	Ouvrez Firefox, cliquez sur le bouton du compte en haut à droite et connectez-vous à un compte Mozilla.
Open file	Ouvrir le fichier
Open it from its shortcut, or from the DRDirect PC Cleaner. Don't have it? Contact DRDirect.	Ouvrez-le depuis son raccourci, ou depuis DRDirect Nettoyeur PC. Vous ne l’avez pas ? Contactez DRDirect.
Open it from the DRDirect PC Cleaner and enter the key DRDirect gave you.	Ouvrez-le depuis DRDirect Nettoyeur PC et entrez la clé que DRDirect vous a donnée.
Open its folder	Ouvrir son dossier
Open reports folder	Ouvrir le dossier des rapports
Open the Cleaner as administrator and tick "Shred deleted files" to wipe the free space too.	Ouvrez le Cleaner en administrateur et cochez « Détruire les fichiers supprimés » pour nettoyer aussi l’espace libre.
Open the Cleaner as administrator first - clearing the logs needs it.	Ouvrez d’abord le Cleaner en administrateur - c’est nécessaire pour effacer les journaux.
Open the Cleaner from its own folder, or use its Remove programs button to open this window next time.	Ouvrez le Cleaner depuis son dossier, ou utilisez son bouton Retirer des programmes pour ouvrir cette fenêtre la prochaine fois.
Open the DRDirect Uninstaller Program to remove programs you no longer want	Ouvrir le programme de désinstallation DRDirect pour retirer les programmes dont vous ne voulez plus
Open the containing folder with this file highlighted	Ouvrir le dossier avec ce fichier en surbrillance
Open the {0} drivers page for this board	Ouvrir la page des pilotes {0} pour cette carte mère
Open this file so you can see exactly what it is	Ouvrir ce fichier pour voir exactement ce que c’est
Open {0}, click the profile picture at the top right and sign in.	Ouvrez {0}, cliquez sur la photo de profil en haut à droite et connectez-vous.
Opening Microsoft's download page instead. Click the first "Download now" button (Windows 11 Setup Wizard).	Ouverture de la page de téléchargement de Microsoft à la place. Cliquez sur le premier bouton « Télécharger maintenant » (Assistant d’installation de Windows 11).
Opening Microsoft's download page so you can install it by hand.	Ouverture de la page de téléchargement de Microsoft pour l’installer à la main.
Opening Windows Update in Settings instead.	Ouverture de Windows Update dans Paramètres à la place.
Opening the Cleaner...	Ouverture du Cleaner...
Opening the Duplicate Finder so you can enter its code.	Ouverture du Duplicate Finder pour entrer son code.
Opening the Windows ISO...	Ouverture de l’ISO de Windows...
Opens Edge so you can change its search engine from Bing to Google: Settings, search for "search engine", then pick Google under "Search engine used in the address bar". Edge keeps this choice to itself, so the last click is yours.	Ouvre Edge pour que vous changiez son moteur de recherche de Bing à Google : Paramètres, cherchez « moteur de recherche », puis choisissez Google sous « Moteur de recherche utilisé dans la barre d’adresses ». Edge garde ce choix pour lui, donc le dernier clic est le vôtre.
Opens Edge so you can pick Microsoft Bing as its search engine again.	Ouvre Edge pour que vous remettiez Microsoft Bing comme moteur de recherche.
Opens Edge so you can switch off the Copilot button on the toolbar: Settings, search for Copilot, switch the button off. The newest Edge keeps this switch to itself, so the last click is yours.	Ouvre Edge pour que vous désactiviez le bouton Copilot de la barre d’outils : Paramètres, cherchez Copilot, désactivez le bouton. Le plus récent Edge garde ce réglage pour lui, donc le dernier clic est le vôtre.
Opens Edge so you can switch the Copilot button back on.	Ouvre Edge pour que vous réactiviez le bouton Copilot.
Opens Gmail settings in the web browser: untick the Smart features boxes and click Save changes. Google keeps this switch in the Google account, so the last click is yours.	Ouvre les paramètres de Gmail dans le navigateur : décochez les cases des fonctionnalités intelligentes et cliquez sur Enregistrer les modifications. Google garde ce réglage dans le compte Google, donc le dernier clic est le vôtre.
Opens Gmail settings so you can tick Smart features again.	Ouvre les paramètres de Gmail pour que vous recochiez les fonctionnalités intelligentes.
Opens Microsoft PC Manager, or its Microsoft Store page if it is not installed	Ouvre Microsoft PC Manager, ou sa page du Microsoft Store s’il n’est pas installé
Opens Word so you can switch Copilot off: File > Options > Copilot, untick Enable Copilot, then OK. Do the same in Excel and PowerPoint. Office keeps this switch inside each app, so the last click is yours.	Ouvre Word pour que vous désactiviez Copilot : Fichier > Options > Copilot, décochez Activer Copilot, puis OK. Faites pareil dans Excel et PowerPoint. Office garde ce réglage dans chaque appli, donc le dernier clic est le vôtre.
Opens Word so you can tick Enable Copilot again.	Ouvre Word pour que vous recochiez Activer Copilot.
Opens Zoom so you can switch AI Companion back on.	Ouvre Zoom pour que vous réactiviez AI Companion.
Opens in its own window.	S’ouvre dans sa propre fenêtre.
Opens the Claude website again in the browsers where the Cleaner blocked it.	Rouvre le site de Claude dans les navigateurs où le Cleaner l’avait bloqué.
Opens the Copilot app in the Microsoft Store so you can install it again.	Ouvre l’appli Copilot dans le Microsoft Store pour que vous la réinstalliez.
Opens the Microsoft 365 Copilot app in the Microsoft Store so you can install it again.	Ouvre l’appli Microsoft 365 Copilot dans le Microsoft Store pour que vous la réinstalliez.
Opens the Windows memory test. It is the thorough way to find faulty RAM, but it needs a restart: Windows asks whether to restart now or at the next start, and the test can take 1 hour or more depending on your system. The Cleaner never restarts the PC by itself.	Ouvre le test de mémoire de Windows. C’est la façon complète de trouver de la RAM défectueuse, mais il faut redémarrer : Windows demande s’il faut redémarrer maintenant ou au prochain démarrage, et le test peut prendre 1 heure ou plus selon votre système. Le Cleaner ne redémarre jamais le PC de lui-même.
Opens the Windows page where Smart App Control is switched on or off. The Cleaner changes nothing itself.	Ouvre la page de Windows où l’on active ou désactive le Contrôle intelligent des applications. Le Cleaner ne change rien lui-même.
Opens the official Brave download page.	Ouvre la page officielle de téléchargement de Brave.
Opens the official ChatGPT download page.	Ouvre la page officielle de téléchargement de ChatGPT.
Opens the official Chrome download page.	Ouvre la page officielle de téléchargement de Chrome.
Opens the official Claude download page.	Ouvre la page officielle de téléchargement de Claude.
Opens the official Firefox download page.	Ouvre la page officielle de téléchargement de Firefox.
Opus audio	Audio Opus
Other things you can do	Autres choses que vous pouvez faire
Owner	Propriétaire
Owner password	Mot de passe du propriétaire
Owner tools	Outils du propriétaire
PC Cleaner	Nettoyeur PC
PC checkup	Bilan du PC
PDF document	Document PDF
PHP on this PC needs a security update	PHP sur ce PC a besoin d’une mise à jour de sécurité
PHP security check	Vérification de sécurité PHP
PNG image	Image PNG
PROBLEM FOUND	PROBLÈME TROUVÉ
PROBLEM FOUND: PHP on this PC is open to the PHP2Shell flaw (CVE-2026-109618 / CVE-2026-109619). Update to PHP 8.2.35, 8.3.36, 8.4.27 or 8.5.12 or newer, and keep any PHP web server off the internet until then. Nothing was changed.	PROBLÈME TROUVÉ : PHP sur ce PC est exposé à la faille PHP2Shell (CVE-2026-109618 / CVE-2026-109619). Mettez à jour vers PHP 8.2.35, 8.3.36, 8.4.27 ou 8.5.12 ou plus récent, et gardez tout serveur Web PHP hors d’Internet d’ici là. Rien n’a été changé.
PUT IT BACK ON	LA REMETTRE SUR
Packs the files your browsers keep their history, icons and autofill in, so they take less space and search faster. Nothing is deleted. Passwords and cookies are never touched. Close your browsers first - any that are open are skipped.	Compacte les fichiers où vos navigateurs gardent l’historique, les icônes et la saisie automatique, pour qu’ils prennent moins de place et cherchent plus vite. Rien n’est supprimé. Les mots de passe et témoins (cookies) ne sont jamais touchés. Fermez d’abord vos navigateurs - ceux qui sont ouverts sont ignorés.
Part of the DRDirect PC Cleaner.	Fait partie de DRDirect Nettoyeur PC.
Partly removed (in use?):	Retiré en partie (en cours d’utilisation ?) :
Past results	Résultats passés
Paste the code DRDirect sent you, then press Activate.	Collez le code que DRDirect vous a envoyé, puis appuyez sur Activer.
Paste the code DRDirect sent you.	Collez le code que DRDirect vous a envoyé.
Path	Chemin
Pause	Pause
Paused {0} startup program(s) so the Advanced scan runs on its own: {1}	{0} programme(s) au démarrage mis en pause pour que l’analyse Avancée tourne seule : {1}
Paused. Nothing is running now. Press Start to carry on, or Stop to end the scan here.	En pause. Rien ne tourne maintenant. Appuyez sur Démarrer pour continuer, ou sur Arrêter pour finir l’analyse ici.
Paused. Press Start to carry on with the next step.	En pause. Appuyez sur Démarrer pour passer à l’étape suivante.
Pauses after the step that is running now. Press Start to carry on.	Met en pause après l’étape en cours. Appuyez sur Démarrer pour continuer.
Pausing after this step...	Pause après cette étape...
Permanently delete all {0} maintenance report(s)?	Supprimer définitivement les {0} rapport(s) d’entretien ?
Permanently removes Recycle Bin contents from available fixed drives.	Supprime définitivement le contenu de la Corbeille des disques fixes disponibles.
Phone video	Vidéo de téléphone
Photoshop file	Fichier Photoshop
Pick a folder and press Scan. Every match is proved byte-for-byte before it is shown.	Choisissez un dossier et appuyez sur Analyser. Chaque correspondance est vérifiée octet par octet avant d’être affichée.
Pick a level to see its steps. Nothing has run yet, and you confirm before anything starts.	Choisissez un niveau pour voir ses étapes. Rien n’a encore été fait, et vous confirmez avant que quoi que ce soit commence.
Pick a program's folder and remove it, even if it isn't in the list.	Choisissez le dossier d’un programme et retirez-le, même s’il n’est pas dans la liste.
Pick what you want to do. Each one shows you the steps.	Choisissez ce que vous voulez faire. Chacun vous montre les étapes.
Pick where to look for duplicates. Subfolders are included.	Choisissez où chercher des doublons. Les sous-dossiers sont inclus.
Pictures	Images
Places	Emplacements
Plan stopped safely	Plan arrêté en toute sécurité
Playlist	Liste de lecture
Please close {0} and the DRDirect Uninstaller, then click Retry.	Fermez {0} et le désinstalleur DRDirect, puis cliquez sur Réessayer.
Please leave this window open - it is working.	Laissez cette fenêtre ouverte - elle travaille.
Please read first	À lire d’abord
Please read first  :)	À lire d’abord  :)
Please restart Windows manually from the Start menu.	Redémarrez Windows vous-même depuis le menu Démarrer.
Please wait until the cleaning is finished, then open Clone & Backup.	Attendez la fin du nettoyage, puis ouvrez Copie et sauvegarde.
Please wait, I am analyzing your system for better performance, to make DRDirect run better for you...	Un instant, j’analyse votre système pour de meilleures performances, afin que DRDirect fonctionne mieux pour vous...
Please wait...	Veuillez patienter...
Plug in a USB flash drive you do not need.	Branchez une clé USB dont vous n’avez pas besoin.
Plug in a USB stick (any size from 1 GB), then press Look again. A new one replaces a lost or broken Rescue USB.	Branchez une clé USB (de 1 Go ou plus), puis appuyez sur Regarder de nouveau. Une nouvelle remplace une clé de secours perdue ou brisée.
Plug in a USB stick of at least 8 GB, then press Windows install USB again.	Branchez une clé USB d’au moins 8 Go, puis appuyez de nouveau sur Clé USB d’installation de Windows.
Plug in the drive to copy onto.	Branchez le disque qui reçoit la copie.
Plug in the drive to restore onto.	Branchez le disque sur lequel restaurer.
Point here to see them all.	Pointez ici pour les voir tous.
Policies	Stratégies
Polishing the pixels...	On fait briller les pixels...
Power and heat check	Vérification de l’alimentation et de la chaleur
Power and heat: All good	Alimentation et chaleur : tout va bien
Power and heat: Please check this soon	Alimentation et chaleur : à vérifier bientôt
Power and heat: Something to check	Alimentation et chaleur : quelque chose à vérifier
Power cut while working: {0} time(s).  Spare cells left: {1}%.	Coupures de courant en fonctionnement : {0} fois.  Cellules de réserve restantes : {1} %.
Preparing {0} (this takes a while)...	Préparation de {0} (cela prend un moment)...
Preparing…	Préparation…
Press Browse to pick the backup file.	Appuyez sur Parcourir pour choisir le fichier de sauvegarde.
Press Cancel to keep your PC on.	Appuyez sur Annuler pour garder votre PC allumé.
Press Enter to close	Appuyez sur Entrée pour fermer
Press Enter to close this window	Appuyez sur Entrée pour fermer cette fenêtre
Press Show all tools	Appuyez sur Afficher tous les outils
Press Show all tools.	Appuyez sur Afficher tous les outils.
Previous Windows installation (Windows.old)	Ancienne installation de Windows (Windows.old)
Problem found: one or more drives need attention	Problème trouvé : un ou plusieurs disques demandent votre attention
Processor	Processeur
Processor work, added up over all threads:	Travail du processeur, additionné sur tous les fils :
Processor:       {0} threads, {1} used for compressing	Processeur :     {0} fils, {1} pour la compression
Product	Produit
Program	Programme
Program component	Composant de programme
Program name cache (MUICache)	Cache des noms de programmes (MUICache)
Program's exact name:	Nom exact du programme :
Programs	Programmes
Programs starting with Windows: {0}	Programmes qui démarrent avec Windows : {0}
Progress	Progression
Properties	Propriétés
Protected mode	Mode protégé
Protection is on, drives are fine and there is room to spare.	La protection est active, les disques vont bien et il reste de la place.
Proxy settings: none set.	Réglages de proxy : aucun.
Publisher	Éditeur
Put back the {0} items that were removed for "{1}"?	Remettre en place les {0} éléments retirés pour « {1} » ?
Puts a backup file back onto a drive, so the drive is just like it was when you saved it.	Remet un fichier de sauvegarde sur un disque, pour que le disque soit comme au moment de la sauvegarde.
Puts back what the last cleanup removed. This only works for 24 hours.	Remet en place ce que le dernier nettoyage a retiré. Ça ne fonctionne que pendant 24 heures.
Puts the Adobe Acrobat AI settings back exactly as they were.	Remet les réglages d’IA d’Adobe Acrobat exactement comme avant.
Puts the Brave AI settings back exactly as they were.	Remet les réglages d’IA de Brave exactement comme avant.
Puts the Chrome AI settings back exactly as they were.	Remet les réglages d’IA de Chrome exactement comme avant.
Puts the Edge AI settings back exactly as they were.	Remet les réglages d’IA d’Edge exactement comme avant.
Puts the Firefox AI settings back exactly as they were.	Remet les réglages d’IA de Firefox exactement comme avant.
Puts the Start menu search settings back exactly as they were.	Remet les réglages de recherche du menu Démarrer exactement comme avant.
Puts the Windows AI settings back exactly as they were.	Remet les réglages d’IA de Windows exactement comme avant.
Puts the ads and suggestions settings back exactly as they were before "Windows 11: turn off ads and suggestions" changed them. Does nothing if that option was never run.	Remet les réglages de publicités et suggestions exactement comme avant que « Windows 11 : désactiver les publicités et suggestions » les change. Ne fait rien si cette option n’a jamais été lancée.
Puts the telemetry services, scheduled tasks and policies back exactly as they were before "Turn off Windows telemetry" changed them. Does nothing if that option was never run.	Remet les services de télémétrie, les tâches planifiées et les stratégies exactement comme avant que « Désactiver la télémétrie de Windows » les change. Ne fait rien si cette option n’a jamais été lancée.
Puts the typing settings back exactly as they were before "Stop sending typing data to Microsoft" changed them. Does nothing if that option was never run.	Remet les réglages de saisie exactement comme avant que « Arrêter d’envoyer les données de saisie à Microsoft » les change. Ne fait rien si cette option n’a jamais été lancée.
Putting everything back...	Remise en place de tout...
Question	Question
Questionable	Douteux
Queued and archived crash reports	Rapports de plantage en attente et archivés
Quick	Rapide
Quick scan	Analyse rapide
Quick scan refused - ignored for 3 days	Analyse rapide refusée - ignorée pendant 3 jours
Quick scan:	Analyse rapide :
Quick scan: never - overdue	Analyse rapide : jamais - en retard
Quick scan: {0} - due in {1}	Analyse rapide : {0} - prévue dans {1}
Quick scan: {0} - next in {1}	Analyse rapide : {0} - prochaine dans {1}
Quick scan: {0} - overdue by {1}	Analyse rapide : {0} - en retard de {1}
QuickTime video	Vidéo QuickTime
Quiet uninstall	Désinstallation silencieuse
RAR archive	Archive RAR
RAW photo	Photo RAW
RECLAIM SPACE	RÉCUPÉRER DE L’ESPACE
RESCUE SYSTEM	SYSTÈME DE SECOURS
RESTART REQUIRED	REDÉMARRAGE NÉCESSAIRE
Read	Lecture
Read each item first. DRDirect is not responsible for what you tick unread.	Lisez chaque élément d’abord. DRDirect n’est pas responsable de ce que vous cochez sans lire.
Read head parked {0} times.	Tête de lecture rangée {0} fois.
Read me: a short, friendly note	À lire : une courte note amicale
Read the list of programs again	Relire la liste des programmes
Reading is the slowest part: the processor waits for the drive to deliver the data.	La lecture est la partie la plus lente : le processeur attend que le disque livre les données.
Reading the Windows Store apps...	Lecture des applications du Windows Store...
Reading the drive	Lecture du disque
Reading the programs on this PC...	Lecture des programmes de ce PC...
Reads the health information your drives report about themselves, including estimated life left and read errors. Nothing is changed or deleted.	Lit les informations de santé que vos disques donnent sur eux-mêmes, y compris la vie restante estimée et les erreurs de lecture. Rien n’est changé ni supprimé.
Ready	Prêt
Ready to copy onto the smaller drive?	Prêt à copier sur le disque plus petit ?
Ready to copy?	Prêt à copier ?
Ready to create the Rescue USB on {0}?	Prêt à créer la clé USB de secours sur {0} ?
Ready to restore?	Prêt à restaurer ?
RealMedia video	Vidéo RealMedia
Rebuilds the Windows font cache. It fixes missing, blank or wrong-looking fonts. Fonts themselves are not touched. A restart is recommended afterwards.	Refait le cache des polices de Windows. Cela répare les polices manquantes, vides ou mal affichées. Les polices elles-mêmes ne sont pas touchées. Un redémarrage est conseillé ensuite.
Rebuilt automatically as you browse files	Refait automatiquement quand vous parcourez les fichiers
Recall could not be installed: {0}	Recall n’a pas pu être installé : {0}
Recall could not be uninstalled: {0}	Recall n’a pas pu être désinstallé : {0}
Recall is not installed on this PC. Nothing was changed.	Recall n’est pas installé sur ce PC. Rien n’a été changé.
Recall was installed again. Restart Windows to finish.	Recall a été réinstallé. Redémarrez Windows pour terminer.
Recall was uninstalled. Restart Windows to finish. Its "Reinstall" button brings it back.	Recall a été désinstallé. Redémarrez Windows pour terminer. Son bouton « Réinstaller » le ramène.
Recall, Click to Do and the AI in Paint and Notepad: {0}	Recall, Click to Do et l’IA dans Paint et le Bloc-notes : {0}
Recall, Click to Do, and the AI in Paint and Notepad are now off. They are gone after the restart.	Recall, Click to Do et l’IA dans Paint et le Bloc-notes sont maintenant désactivés. Ils disparaissent après le redémarrage.
Recent documents list	Liste des documents récents
Recovered once removed	Récupéré une fois retiré
Recovery	Récupération
Recycle Bin	Corbeille
Recycle Bin contents will be permanently removed.	Le contenu de la Corbeille sera supprimé définitivement.
Reference code:	Code de référence :
Refusing to delete a drive root:	Refus de supprimer la racine d’un disque :
Refusing to wipe the Windows drive.	Refus d’effacer le disque Windows.
Registry	Registre
Registry entry	Entrée de registre
Regular cleanup: temporary files, browser caches, Recycle Bin, Prefetch, old Windows Update leftovers, and caches Windows rebuilds by itself.	Nettoyage régulier : fichiers temporaires, caches des navigateurs, Corbeille, Prefetch, restes d’anciennes mises à jour Windows et caches que Windows refait tout seul.
Reinstall	Réinstaller
Reinstall Brave	Réinstaller Brave
Reinstall Chrome	Réinstaller Chrome
Reinstall Firefox	Réinstaller Firefox
Reinstall the ChatGPT app	Réinstaller l’appli ChatGPT
Reinstall the Claude app	Réinstaller l’appli Claude
Reinstall the Copilot app	Réinstaller l’appli Copilot
Reinstall the Microsoft 365 Copilot app	Réinstaller l’appli Microsoft 365 Copilot
Release IP address	Libérer l’adresse IP
Reload NetBIOS name cache	Recharger le cache des noms NetBIOS
Reload uninstallers	Recharger les désinstalleurs
Reminder: this PC has not been restarted since the last clean, and Windows may still be finishing the changes.	Rappel : ce PC n’a pas été redémarré depuis le dernier nettoyage, et Windows termine peut-être encore les changements.
Removable	Amovible
Remove	Retirer
Remove everything DRDirect from this PC?	Retirer tout ce qui vient de DRDirect de ce PC ?
Remove from a folder...	Retirer depuis un dossier...
Remove from the list only	Retirer de la liste seulement
Remove selected programs	Retirer les programmes choisis
Remove the ChatGPT app	Retirer l’appli ChatGPT
Remove the Claude app	Retirer l’appli Claude
Remove the ticked programs	Retirer les programmes cochés
Remove the ticked programs without questions	Retirer les programmes cochés sans questions
Remove these {0} apps?	Retirer ces {0} applications ?
Remove these {0} programs {1}?	Retirer ces {0} programmes {1} ?
Remove this copy	Retirer cette copie
Remove ticked apps	Retirer les applications cochées
Remove tracked install	Retirer une installation suivie
Remove tracked install...	Retirer une installation suivie...
Remove {0} from this PC?	Retirer {0} de ce PC ?
Removed website data {0} of {1}.	Données de site {0} sur {1} retirées.
Removed {0} old Windows Update backup folder(s).	{0} ancien(s) dossier(s) de sauvegarde de Windows Update retiré(s).
Removed {0} older restore point(s); the most recent one was kept.	{0} ancien(s) point(s) de restauration retiré(s) ; le plus récent a été gardé.
Removes SoftwareDistribution.old and catroot2.old, copies left behind by an earlier Windows Update fix. Windows no longer uses them. The Windows Update folders in use are never touched.	Retire SoftwareDistribution.old et catroot2.old, des copies laissées par une ancienne réparation de Windows Update. Windows ne s’en sert plus. Les dossiers de Windows Update utilisés ne sont jamais touchés.
Removes hidden $Recycle.Bin folders from fixed drives so Windows can rebuild them.	Retire les dossiers cachés $Recycle.Bin des disques fixes pour que Windows les refasse.
Removes queued and archived crash reports waiting to be sent to Microsoft.	Retire les rapports de plantage en attente d’envoi à Microsoft et ceux archivés.
Removes saved crash dump files (Memory.dmp and Minidump). These are only useful for diagnosing a specific past crash.	Retire les fichiers de vidage de plantage (Memory.dmp et Minidump). Ils ne servent qu’à diagnostiquer un plantage passé précis.
Removes superseded Windows component versions.	Retire les anciennes versions remplacées des composants Windows.
Removes temporary files no longer needed by Windows or applications.	Retire les fichiers temporaires dont Windows ou les applications n’ont plus besoin.
Removes the ChatGPT app, including a regular installed copy. Chats saved in the account are not deleted.	Retire l’appli ChatGPT, y compris une copie installée normalement. Les conversations enregistrées dans le compte ne sont pas supprimées.
Removes the Claude app, including a regular installed copy. Chats saved in the account are not deleted.	Retire l’appli Claude, y compris une copie installée normalement. Les conversations enregistrées dans le compte ne sont pas supprimées.
Removes the Copilot app for every account and stops Windows adding it to new accounts.	Retire l’appli Copilot pour tous les comptes et empêche Windows de l’ajouter aux nouveaux comptes.
Removes the Microsoft 365 Copilot app for every account. Word, Excel and your documents are not touched.	Retire l’appli Microsoft 365 Copilot pour tous les comptes. Word, Excel et vos documents ne sont pas touchés.
Removes the Recall feature from Windows altogether. Takes effect after a restart.	Retire complètement la fonction Recall de Windows. S’applique après un redémarrage.
Removes the old copy of Windows kept after a big Windows update, using Windows Disk Cleanup. It can free 10-30 GB. You can NOT go back to the earlier Windows afterwards. Windows removes it by itself after about 10 days anyway.	Retire l’ancienne copie de Windows gardée après une grosse mise à jour, avec le Nettoyage de disque de Windows. Cela peut libérer 10 à 30 Go. Vous ne pourrez PAS revenir à l’ancien Windows ensuite. Windows la retire de lui-même après environ 10 jours de toute façon.
Removes the ticked programs quietly, without asking for each one.	Retire les programmes cochés en silence, sans demander pour chacun.
Removing	Retrait
Removing leftovers	Retrait des restes
Removing programs	Retrait des programmes
Removing the leftovers. Everything is backed up first...	Retrait des restes. Tout est sauvegardé d’abord...
Removing what "{0}" added. Everything is backed up first...	Retrait de ce que « {0} » a ajouté. Tout est sauvegardé d’abord...
Removing {0}  ({1} of {2})...	Retrait de {0}  ({1} sur {2})...
Renew IP address	Renouveler l’adresse IP
Repair	Réparer
Repairs the Windows component store using DISM RestoreHealth.	Répare le magasin de composants de Windows avec DISM RestoreHealth.
Reports are stored locally and include selected tasks, timestamps, results, warnings, and errors.	Les rapports sont gardés sur ce PC et contiennent les tâches choisies, les heures, les résultats, les avertissements et les erreurs.
Rescue USB	USB secours
Reset IPv4 stack	Réinitialiser la pile IPv4
Reset IPv6 stack	Réinitialiser la pile IPv6
Reset Reliability Monitor	Réinitialiser le Moniteur de fiabilité
Reset Winsock catalog	Réinitialiser le catalogue Winsock
Resets Windows Update services, caches, Winsock, and the WinHTTP proxy.	Réinitialise les services et caches de Windows Update, Winsock et le proxy WinHTTP.
Restart failed:	Le redémarrage a échoué :
Restart it yourself when you are ready.	Redémarrez-le vous-même quand vous êtes prêt.
Restart later	Redémarrer plus tard
Restart now	Redémarrer maintenant
Restart now? Save your open work first.	Redémarrer maintenant ? Enregistrez d’abord votre travail ouvert.
Restart the PC to finish installing the updates.	Redémarrez le PC pour finir d’installer les mises à jour.
Restart when done	Redémarrer à la fin
Restore	Restaurer
Restore TCP auto-tuning to normal	Remettre le réglage automatique TCP à la normale
Restore point made: DRDirect Uninstaller is removing {0}	Point de restauration créé : le désinstalleur DRDirect retire {0}
Restore typing settings	Rétablir les réglages de saisie
Restoring	Restauration
Results	Résultats
Retry	Réessayer
Return to dashboard	Retour au tableau de bord
Review maintenance plan	Revoir le plan d’entretien
Review selected plan	Revoir le plan choisi
Rich text	Texte enrichi
Right away (10 seconds after it finishes)	Tout de suite (10 secondes après la fin)
Run	Lancer
Run 'PHP security check' under Health to see which one.	Lancez « Vérification de sécurité PHP » sous Santé pour voir lequel.
Run Defender operations independently. Existing exclusions are never removed automatically.	Faites les opérations Defender séparément. Les exclusions existantes ne sont jamais retirées automatiquement.
Run box history	Historique de la boîte Exécuter
Run selected tasks	Lancer les tâches choisies
Run this command	Lancer cette commande
Running	En cours
Running for	En cours depuis
Running maintenance plan	Plan d’entretien en cours
Runs one Microsoft Defender full scan and nothing else. It can take a long time.	Lance une seule analyse complète de Microsoft Defender, rien d’autre. Cela peut être long.
Runs the Windows Disk Cleanup profile for the C: drive.	Lance le Nettoyage de disque de Windows pour le disque C:.
Runs the advanced uninstall options on the ticked program.	Lance les options de désinstallation avancées sur le programme coché.
SAFE SCAN	ANALYSE SÛRE
SAVE THIS DRIVE	SAUVEGARDER CE DISQUE
SEARCHING IN	RECHERCHE DANS
SELECTED SCAN	ANALYSE CHOISIE
SERIOUS PROBLEM	PROBLÈME GRAVE
SHA-256 {0}...  -  verified byte-for-byte	SHA-256 {0}...  -  vérifié octet par octet
SIGNS YOU OUT	VOUS DÉCONNECTE
SPACE TO FREE	ESPACE À LIBÉRER
SSD speed	Vitesse du SSD
START HERE	COMMENCEZ ICI
STEP 1	ÉTAPE 1
STEP 2	ÉTAPE 2
STEP 3	ÉTAPE 3
SVG graphic	Graphique SVG
Safe	Sûr
Safe steps plus more cleanup. Cookies stay off.	Les étapes Sûres plus un nettoyage plus poussé. Les témoins (cookies) restent décochés.
Safety	Sécurité
Safety blocked deletion outside the approved root: {0}	Par sécurité, la suppression hors du dossier autorisé a été bloquée : {0}
Same SHA-256	Même SHA-256
Same size	Même taille
Save	Enregistrer
Save a Windows restore point (safety net)	Créer un point de restauration Windows (filet de sécurité)
Save all open work before restarting. Restart this PC now?	Enregistrez tout votre travail ouvert avant de redémarrer. Redémarrer ce PC maintenant ?
Save all open work before shutting down. Shut down this PC now?	Enregistrez tout votre travail ouvert avant d’éteindre. Éteindre ce PC maintenant ?
Save the image on a drive with a letter, such as D:.	Enregistrez la sauvegarde sur un disque avec une lettre, comme D:.
Saved Games	Parties enregistrées
Saves a Windows restore point before anything changes, so Windows itself can go back. If Windows cannot make one, the Cleaner says so and carries on with its own backups.	Crée un point de restauration Windows avant tout changement, pour que Windows puisse revenir en arrière. Si Windows ne peut pas en créer un, le Cleaner le dit et continue avec ses propres copies.
Saves a whole drive into one backup file that you can put back later. The drive itself is not changed.	Enregistre un disque entier dans un seul fichier de sauvegarde que vous pourrez remettre plus tard. Le disque lui-même n’est pas changé.
Saving the Rescue system to this PC...	Enregistrement du système de secours sur ce PC...
Scan all Windows accounts for leftovers	Chercher des restes dans tous les comptes Windows
Scan all of {0} as well. {1} free of {2}.	Analyser aussi tout {0}. {1} libres sur {2}.
Scan complete	Analyse terminée
Scan failed: {0}	L’analyse a échoué : {0}
Scan for duplicates	Chercher des doublons
Scan now?	Analyser maintenant ?
Scan stopped.	Analyse arrêtée.
Scan:      Windows Defender {0} scan	Analyse :  analyse {0} de Windows Defender
Scanning	Analyse en cours
Scans all accessible files. This may take several hours.	Analyse tous les fichiers accessibles. Cela peut prendre plusieurs heures.
Scans common threat locations without changing exclusions.	Analyse les endroits habituels des menaces sans changer les exclusions.
Scans protected Windows files and repairs damaged copies.	Analyse les fichiers protégés de Windows et répare les copies endommagées.
Scans refused in the last 30 days: {0} (quick {1}, full {2}). Last:	Analyses refusées dans les 30 derniers jours : {0} (rapides {1}, complètes {2}). Dernière :
Scheduled task "{0}" runs from an unusual place: {1}	La tâche planifiée « {0} » se lance d’un endroit inhabituel : {1}
Scheduled tasks (not Microsoft): none run from unusual places.	Tâches planifiées (hors Microsoft) : aucune ne se lance d’un endroit inhabituel.
Scroll down	Défiler vers le bas
Scroll down for more tools	Défilez vers le bas pour plus d’outils
Scroll up	Défiler vers le haut
Search	Recherche
Search AI items (Copilot, Edge...)	Chercher des éléments d’IA (Copilot, Edge...)
Search engine used in the address bar	Moteur de recherche utilisé dans la barre d’adresses
Search for this board's drivers	Chercher les pilotes de cette carte mère
Seconds spent (the threads overlap, so these do not add up to the total):	Secondes passées (les fils travaillent en même temps, donc la somme ne donne pas le total) :
Secure	Secure
Secure can take a long time, and if the battery runs out the image is lost. Please plug in the charger and keep the lid open until it is done.	Secure peut être long, et si la pile se vide, la sauvegarde est perdue. Branchez le chargeur et gardez l’écran ouvert jusqu’à la fin.
Secure {0} into:	Sauvegarder {0} dans :
Security	Sécurité
Security alert - PHP	Alerte de sécurité - PHP
Security checkup	Bilan de sécurité
See all	Tout voir
See past results	Voir les résultats passés
See what is new and update	Voir les nouveautés et mettre à jour
See what the Cleaner did, open the reports, and undo changes to settings	Voir ce que le Cleaner a fait, ouvrir les rapports et annuler les changements de réglages
Select cleanup items after reviewing the estimated impact. Passwords, bookmarks, personal documents, and active sessions remain protected unless cookie cleanup is explicitly selected.	Choisissez les éléments à nettoyer après avoir vu l’effet prévu. Les mots de passe, favoris, documents personnels et sessions ouvertes restent protégés, sauf si le nettoyage des témoins (cookies) est expressément choisi.
Select down to...	Sélectionner jusqu’à...
Select exactly what you want to run. Nothing starts until you review and confirm the plan.	Choisissez exactement ce que vous voulez faire. Rien ne commence avant que vous ayez vérifié et confirmé le plan.
Select none	Ne rien sélectionner
Select using checkboxes	Sélectionner avec des cases à cocher
Selected tasks:	Tâches choisies :
Serial number: not reported	Numéro de série : non indiqué
Serial number: {0}	Numéro de série : {0}
Serious: this needs attention now. Click to check again.	Grave : cela demande votre attention maintenant. Cliquez pour revérifier.
Service	Service
Services not checked:	Services non vérifiés :
Setting up the stick...	Préparation de la clé...
Settings	Paramètres
Settings changes can be undone.	Les changements de réglages peuvent être annulés.
Settings is open at Text input. Under "Customize Copilot key on keyboard", choose Copilot.	Paramètres est ouvert à Saisie de texte. Sous « Personnaliser la touche Copilot du clavier », choisissez Copilot.
Settings is open at Text input. Under "Customize Copilot key on keyboard", choose Search.	Paramètres est ouvert à Saisie de texte. Sous « Personnaliser la touche Copilot du clavier », choisissez Rechercher.
Setup	Installation
Shortcuts	Raccourcis
Shortcuts to documents you opened, not the documents	Raccourcis vers les documents ouverts, pas les documents eux-mêmes
Show Windows updates	Afficher les mises à jour Windows
Show advanced options	Afficher les options avancées
Show all tools	Afficher tous les outils
Show available updates	Voir les mises à jour disponibles
Show each item	Afficher chaque élément
Show each item - change just one thing	Afficher chaque élément - changer une seule chose
Show in folder	Afficher dans le dossier
Show in the registry	Afficher dans le registre
Show items in groups	Afficher les éléments par groupes
Show me	Montrer
Show me first	Me montrer d’abord
Show only broken programs	Afficher seulement les programmes brisés
Show protected items	Afficher les éléments protégés
Show system components	Afficher les composants système
Show unregistered applications	Afficher les applications non enregistrées
Shows about how long a Safe, Medium and Advanced scan would take on this PC	Montre combien de temps environ prendraient les analyses Sûre, Moyenne et Avancée sur ce PC
Shows here after your first clean	S’affiche ici après votre premier nettoyage
Shows only programs whose uninstaller is missing. Click again to show everything.	Affiche seulement les programmes dont le désinstalleur manque. Cliquez de nouveau pour tout afficher.
Shows or hides installed Windows updates in the list.	Affiche ou masque les mises à jour Windows installées dans la liste.
Shows the extra buttons. Click again to hide them.	Affiche les boutons de plus. Cliquez de nouveau pour les masquer.
Shows the memory installed in this PC (size, type, speed), how much is in use, and whether Windows has recorded memory errors in the last 30 days. Only looks - nothing is changed.	Montre la mémoire installée dans ce PC (taille, type, vitesse), combien est utilisée, et si Windows a noté des erreurs de mémoire dans les 30 derniers jours. Regarde seulement - rien n’est changé.
Shows which folders, programs and file types Defender skips, and marks any that look risky. Nothing is ever removed - exclusions you added on purpose, like a work or tools folder, always stay.	Montre quels dossiers, programmes et types de fichiers Defender ignore, et signale ceux qui semblent risqués. Rien n’est jamais retiré - les exclusions ajoutées exprès, comme un dossier de travail ou d’outils, restent toujours.
Shred deleted files	Détruire les fichiers supprimés
Shred deleted files (SSD and NVMe)	Détruire les fichiers supprimés (SSD et NVMe)
Shredded for good on SSD drive(s) {0}. Deleted files there cannot be brought back.	Détruits pour de bon sur le(s) disque(s) SSD {0}. Les fichiers supprimés là ne peuvent plus être récupérés.
Shut down my PC when it finishes	Éteindre mon PC à la fin
Shut down my PC when it finishes (60 seconds, you can cancel)	Éteindre mon PC à la fin (60 secondes, vous pouvez annuler)
Shut down now	Éteindre maintenant
Shut down when done	Éteindre à la fin
Shutting down…	Arrêt en cours…
Sign in to the browser first.	Connectez-vous d’abord au navigateur.
Signed in	Connecté
Size	Taille
Size: {0}  (nothing is missing - Windows counts in 1,024s, so it shows {1} GB)	Taille : {0}  (rien ne manque - Windows compte par 1 024, donc il affiche {1} Go)
Skip	Passer
Skipped - Windows or program file, not safe to remove	Ignoré - fichier de Windows ou de programme, risqué à retirer
Skipped a registry entry:	Entrée de registre ignorée :
Skipped {0}: close it and run this again.	{0} ignoré : fermez-le et relancez ceci.
Skipped: Microsoft Defender does not run in Safe Mode. Restart Windows normally to scan.	Ignoré : Microsoft Defender ne fonctionne pas en mode sans échec. Redémarrez Windows normalement pour analyser.
Skipped: Notepad is open. Close Notepad and run this again.	Ignoré : le Bloc-notes est ouvert. Fermez-le et relancez ceci.
Skipped: Windows cannot make a restore point in Safe Mode. Restart Windows normally to make one.	Ignoré : Windows ne peut pas créer de point de restauration en mode sans échec. Redémarrez Windows normalement pour en créer un.
Slowest part:	Partie la plus lente :
Smallest file  -  slower	Plus petit fichier  -  plus lent
Smart App Control	Contrôle intelligent des applications
SmartCopy	SmartCopy
SmartCopy, Secure, Restore and Rescue USB: copy or back up a whole drive	SmartCopy, Secure, Restauration et clé USB de secours : copier ou sauvegarder un disque entier
So if a PC still crawls after a clean, it is nobody's fault. It may simply be ready to retire to a quiet life on a shelf, with a gold watch and a farewell cake. Give it a good send-off, and when the new one arrives, I will keep that one running nicely too.	Alors si un PC se traîne encore après un nettoyage, ce n’est la faute de personne. Il est peut-être simplement prêt pour une retraite tranquille sur une tablette, avec une montre en or et un gâteau d’adieu. Faites-lui de beaux adieux, et quand le nouveau arrivera, je le garderai en forme lui aussi.
Software	Logiciel
Some apps could not be removed:	Certaines applications n’ont pas pu être retirées :
Some apps may close or restart during their update. Save your work first.	Certaines applis peuvent se fermer ou redémarrer pendant leur mise à jour. Enregistrez votre travail d’abord.
Some damaged Windows system files could not be repaired. Run "DISM RestoreHealth", restart, then run System File Checker again.	Certains fichiers système endommagés de Windows n’ont pas pu être réparés. Lancez « DISM RestoreHealth », redémarrez, puis relancez le Vérificateur des fichiers système.
Some damaged Windows system files were found and repaired. Restart the PC to finish.	Des fichiers système endommagés de Windows ont été trouvés et réparés. Redémarrez le PC pour terminer.
Some items open Gmail, Word, Edge, Settings, the Microsoft Store or a download page at the right place. The last click there is yours - the steps show when it runs.	Certains éléments ouvrent Gmail, Word, Edge, Paramètres, le Microsoft Store ou une page de téléchargement au bon endroit. Le dernier clic là-bas est le vôtre - les étapes s’affichent quand ça se lance.
Some of it could not be removed:	Une partie n’a pas pu être retirée :
Something is already running.	Quelque chose est déjà en cours.
Something went wrong:	Un problème est survenu :
Sony RAW photo	Photo RAW Sony
Sorry, this PC is not strong enough to run 2 at the same time right now.{0}{1}Please wait until {2} is finished and closed.	Désolé, ce PC n’est pas assez puissant pour en faire tourner 2 en même temps pour l’instant.{0}{1}Attendez que {2} soit terminé et fermé.
Sorry, this PC is not strong enough to run all 3 at the same time.{0}{1}Try 2. If that does not work, do one at a time, that will work.	Désolé, ce PC n’est pas assez puissant pour faire tourner les 3 en même temps.{0}{1}Essayez 2. Si ça ne marche pas, faites-les un à la fois, ça marchera.
Sound	Son
Sound device	Périphérique audio
Sounds: a soft chime when a clean finishes, and a small tick when you point at a button	Sons : un doux carillon à la fin d’un nettoyage, et un petit clic quand vous pointez un bouton
Source	Source
Space	Espace
Space is low. Run the Cleanup tasks and the large files list.	L’espace est bas. Lancez les tâches de nettoyage et la liste des gros fichiers.
Speed	Vitesse
Speed and space	Vitesse et espace
Speed test: about {0} MB/s writing ({1}).	Test de vitesse : environ {0} Mo/s en écriture ({1}).
Speed test: not possible on {0}: (full, locked or read-only).	Test de vitesse : impossible sur {0}: (plein, verrouillé ou en lecture seule).
Speed test: this drive has no drive letter, so it was skipped.	Test de vitesse : ce disque n’a pas de lettre, donc il a été ignoré.
Spyware and adware sweep	Recherche de logiciels espions et publicitaires
Start anyway?	Commencer quand même ?
Start now?	Commencer maintenant ?
Start?	Commencer ?
Started	Commencé
Started the {0} paused startup program(s) again.	Les {0} programme(s) au démarrage mis en pause ont été relancés.
Starting the Windows 11 Setup Wizard. Click "Accept and install" in its window.	Lancement de l’Assistant d’installation de Windows 11. Cliquez sur « Accepter et installer » dans sa fenêtre.
Starting the system file check…	Lancement de la vérification des fichiers système…
Starting {0}…	Lancement de {0}…
Starts with Windows from an unusual place: {0}  ({1})	Démarre avec Windows depuis un endroit inhabituel : {0}  ({1})
Startup	Démarrage
Startup apps	Applis au démarrage
Startup programs: all start from normal places.	Programmes au démarrage : tous démarrent d’endroits normaux.
Status	État
Steam and Epic web caches; launchers rebuild them	Caches Web de Steam et Epic ; les lanceurs les refont
Step 1 of 3: recording what is on your PC now.	Étape 1 sur 3 : relevé de ce qui est sur votre PC maintenant.
Step 3 of 3: checking what the installer added.	Étape 3 sur 3 : vérification de ce que l’installateur a ajouté.
Stop	Arrêter
Stop / allow Wand pop-ups	Bloquer / permettre les fenêtres de Wand
Stop after current task	Arrêter après la tâche en cours
Stop it and close the Duplicate Finder? (No = keep it running in the background)	L’arrêter et fermer le Duplicate Finder ? (Non = la laisser continuer en arrière-plan)
Stop now?	Arrêter maintenant ?
Stop now? The target drive will be left only partly written.	Arrêter maintenant ? Le disque cible ne sera écrit qu’en partie.
Stop sending typing data	Arrêter d’envoyer les données de saisie
Stop sending typing data to Microsoft	Arrêter d’envoyer les données de saisie à Microsoft
Stop starting with Windows	Ne plus démarrer avec Windows
Stop waiting for this one	Ne plus attendre celui-ci
Stopped	Arrêté
Stopped: {0}	Arrêté : {0}
Stopping after current task…	Arrêt après la tâche en cours…
Stopping the current operation. Windows will tidy up after it; the scan can be run again at any time.	Arrêt de l’opération en cours. Windows fera le ménage après ; l’analyse peut être relancée à tout moment.
Stops the Start menu search box from sending what you type to Bing and showing web and AI results. Searching your own files and apps still works. Takes effect after you sign out and back in.	Empêche la recherche du menu Démarrer d’envoyer ce que vous tapez à Bing et d’afficher des résultats Web et d’IA. La recherche de vos fichiers et applis fonctionne toujours. S’applique après vous être déconnecté et reconnecté.
Store cache only; apps and purchases are kept	Cache du Store seulement ; les applis et achats sont gardés
Success	Réussi
Summary	Résumé
Switch On or Off AI	Activer ou désactiver l’IA
Switch between the simple view and every tool	Passer de la vue simple à tous les outils
Switch off AI	Désactiver l’IA
Switch off AI in Windows and web browsers	Désactiver l’IA dans Windows et les navigateurs Web
Switch to the DRDirect Cleaner. Use its Remove programs button to come back here.	Passer au Cleaner DRDirect. Utilisez son bouton Retirer des programmes pour revenir ici.
Switched on and off {0} times.	Allumé et éteint {0} fois.
Switched on and off: this drive does not report how many times.	Allumé et éteint : ce disque n’indique pas combien de fois.
Switches "SdbinstMergeDbTask" back on, exactly as Windows has it by default. Does nothing if it is already on.	Réactive « SdbinstMergeDbTask », exactement comme Windows l’a par défaut. Ne fait rien s’il est déjà actif.
Switches Hibernate and Fast Startup back on. Needs free space on C: about the size of your memory. If there is not enough room, the Cleaner leaves it off and tells you to use Sleep instead.	Réactive la veille prolongée et le démarrage rapide. Il faut sur C: environ autant d’espace libre que de mémoire. S’il n’y a pas assez de place, le Cleaner la laisse désactivée et vous conseille la mise en veille à la place.
Switches off "SdbinstMergeDbTask", a Windows task that only helps very old programs run. Some PCs protect it; if so, the Cleaner tells you and leaves it alone. Nothing is deleted, and "Turn the compatibility task back on" undoes it.	Désactive « SdbinstMergeDbTask », une tâche Windows qui aide seulement de très vieux programmes à fonctionner. Certains PC la protègent ; dans ce cas, le Cleaner vous le dit et la laisse tranquille. Rien n’est supprimé, et « Réactiver la tâche de compatibilité » l’annule.
Switches off Recall (the snapshots of your screen), Click to Do, and the AI tools in Paint and Notepad. Takes effect after the restart. "Turn back on" undoes it.	Désactive Recall (les captures de votre écran), Click to Do et les outils d’IA dans Paint et le Bloc-notes. S’applique après le redémarrage. « Réactiver » l’annule.
Switches the Windows firewall, Microsoft Defender real-time protection and Windows Update back on if any of them are off. When another antivirus or firewall is in charge, that part is left alone.	Réactive le pare-feu Windows, la protection en temps réel de Microsoft Defender et Windows Update s’ils sont désactivés. Quand un autre antivirus ou pare-feu s’en occupe, cette partie n’est pas touchée.
Sync	Synchro
System	Système
System File Checker	Vérificateur des fichiers système
System File Checker could not start the Windows Modules Installer service. Restart the PC and run it again.	Le Vérificateur des fichiers système n’a pas pu démarrer le service Programme d’installation des modules Windows. Redémarrez le PC et relancez-le.
System File Checker did not report a result. It was most likely stopped before it finished.	Le Vérificateur des fichiers système n’a pas donné de résultat. Il a sans doute été arrêté avant la fin.
System File Checker finished with exit code {0}.	Le Vérificateur des fichiers système a fini avec le code de sortie {0}.
System File Checker finished.	Le Vérificateur des fichiers système a fini.
System File Checker made no progress{0} for {1} minutes, so the Cleaner stopped waiting for it. Windows was most likely busy installing an update. Restart the PC and run it again.	Le Vérificateur des fichiers système n’a pas avancé{0} pendant {1} minutes, donc le Cleaner a arrêté de l’attendre. Windows installait sans doute une mise à jour. Redémarrez le PC et relancez-le.
System File Checker {0}, so the Cleaner stopped it. Windows is most likely busy installing an update. Let Windows Update finish (Settings > Windows Update), restart the PC, then run System File Checker again. Nothing was changed.	Le Vérificateur des fichiers système {0}, donc le Cleaner l’a arrêté. Windows installe sans doute une mise à jour. Laissez Windows Update finir (Paramètres > Windows Update), redémarrez le PC, puis relancez le Vérificateur des fichiers système. Rien n’a été changé.
System error memory dump files	Fichiers de vidage mémoire d’erreurs système
System error minidump files	Fichiers minidump d’erreurs système
TCP heuristics before reset:	Heuristique TCP avant la réinitialisation :
TEST MODE is active. External Windows operations are simulated and file deletion is limited to the supplied test folder.	Le MODE TEST est actif. Les opérations Windows externes sont simulées et la suppression de fichiers est limitée au dossier de test fourni.
TEST MODE: nothing was changed.	MODE TEST : rien n’a été changé.
TEST MODE: nothing was opened.	MODE TEST : rien n’a été ouvert.
TEST MODE: nothing was uninstalled.	MODE TEST : rien n’a été désinstallé.
TEST MODE: restart was not performed.	MODE TEST : le redémarrage n’a pas été fait.
TEST MODE: the automatic restart was not performed.	MODE TEST : le redémarrage automatique n’a pas été fait.
TEST MODE: would run {0} {1}	MODE TEST : lancerait {0} {1}
TEST MODE: {0} settings were not changed.	MODE TEST : les réglages de {0} n’ont pas été changés.
TEST MODE: {0} was not changed.	MODE TEST : {0} n’a pas été changé.
THIS PC	CE PC
TIFF image	Image TIFF
TO PREVENT LOSING DATA, YOU NEED TO CLEAN SOME SPACE OUT OF {0}: NOW. Click	POUR ÉVITER DE PERDRE DES DONNÉES, VOUS DEVEZ LIBÉRER DE L’ESPACE SUR {0}: MAINTENANT. Cliquez sur
TOTAL SETS: {0}	TOTAL DES GROUPES : {0}
TOTAL THIS SESSION	TOTAL DE CETTE SESSION
TRIAL - 1 DAY LEFT	ESSAI - 1 JOUR RESTANT
TRIAL - {0} DAYS LEFT	ESSAI - {0} JOURS RESTANTS
TRIAL ENDS TODAY	L’ESSAI FINIT AUJOURD’HUI
Take "{0}" off the list of installed programs, without running its uninstaller?	Retirer « {0} » de la liste des programmes installés, sans lancer son désinstalleur ?
Takes a few seconds. Nothing is changed.	Prend quelques secondes. Rien n’est changé.
Takes out only the AI websites the Cleaner blocked.	Retire seulement les sites d’IA que le Cleaner a bloqués.
Taskbar jump lists and Recent Items	Listes de raccourcis de la barre des tâches et éléments récents
Telemetry settings are back to how they were before the Cleaner changed them. Restart Windows so the services start again.	Les réglages de télémétrie sont revenus comme avant que le Cleaner les change. Redémarrez Windows pour que les services redémarrent.
Temperature	Température
Temperature, life left and error counts are not available for this drive (some USB and RAID drives do not report them).	La température, la vie restante et le nombre d’erreurs ne sont pas disponibles pour ce disque (certains disques USB et RAID ne les indiquent pas).
Temporary cache only; logins and chats are kept	Cache temporaire seulement ; les connexions et conversations sont gardées
Test mode: the DRDirect Uninstaller Program would open here.	Mode test : le programme de désinstallation DRDirect s’ouvrirait ici.
Test version of the new DRDirect Uninstaller.	Version d’essai du nouveau désinstalleur DRDirect.
Text file	Fichier texte
Text file (*.txt)|*.txt	Fichier texte (*.txt)|*.txt
That ISO has no Windows image in it.	Cet ISO ne contient pas d’image Windows.
That ISO is not a Windows install ISO.	Cet ISO n’est pas un ISO d’installation de Windows.
That ISO is not for 64-bit Intel and AMD PCs.	Cet ISO n’est pas pour les PC Intel et AMD 64 bits.
That ISO is {0}, but this PC has {1}. Use a {2} ISO.	Cet ISO est {0}, mais ce PC a {1}. Utilisez un ISO de {2}.
That code is not correct for this PC. Check it and try again.	Ce code n’est pas bon pour ce PC. Vérifiez-le et réessayez.
That drive is no longer there.	Ce disque n’est plus là.
That file is no longer there.	Ce fichier n’est plus là.
That file or folder was not found.	Ce fichier ou ce dossier est introuvable.
That folder does not exist:	Ce dossier n’existe pas :
That is a Windows or system folder. It is never removed.	C’est un dossier de Windows ou du système. Il n’est jamais retiré.
That is a lot of startup programs and can slow sign-in. Turn the ones you do not need off in Windows Settings > Apps > Startup. Nothing was changed.	Cela fait beaucoup de programmes au démarrage et peut ralentir l’ouverture de session. Désactivez ceux dont vous n’avez pas besoin dans Paramètres Windows > Applications > Démarrage. Rien n’a été changé.
That is the Windows drive. Nothing was changed.	C’est le disque Windows. Rien n’a été changé.
That key is not correct for this PC. Check it and try again.	Cette clé n’est pas bonne pour ce PC. Vérifiez-la et réessayez.
That password is not right.	Ce mot de passe n’est pas le bon.
The AI Assistant is now off in Adobe Acrobat and Reader. Close Acrobat completely and open it again. Acrobat may say some settings are managed by your organization - that is what keeps the AI off. "Turn back on" removes it.	L’Assistant IA est maintenant désactivé dans Adobe Acrobat et Reader. Fermez Acrobat complètement et rouvrez-le. Acrobat peut dire que certains réglages sont gérés par votre organisation - c’est ce qui garde l’IA désactivée. « Réactiver » l’enlève.
The AI apps you picked will be uninstalled. They can be installed again from the Microsoft Store.	Les applis d’IA choisies seront désinstallées. Elles peuvent être réinstallées depuis le Microsoft Store.
The AI model {0} downloaded could not be fully deleted, probably because {0} is open. Close {0} completely, then run this again.	Le modèle d’IA téléchargé par {0} n’a pas pu être supprimé complètement, sans doute parce que {0} est ouvert. Fermez {0} complètement, puis relancez ceci.
The Advanced scan is set to shut this PC down when it finishes, after a 60 second countdown you can cancel. Pick another choice below if you do not want that.	L’analyse Avancée est réglée pour éteindre ce PC à la fin, après un compte à rebours de 60 secondes que vous pouvez annuler. Choisissez une autre option ci-dessous si vous ne le voulez pas.
The ChatGPT app	L’appli ChatGPT
The Claude app	L’appli Claude
The Claude website is now blocked in {0}. Close and reopen the browser. The Claude app was never touched, and "Turn back on" opens the website again.	Le site de Claude est maintenant bloqué dans {0}. Fermez et rouvrez le navigateur. L’appli Claude n’a jamais été touchée, et « Réactiver » rouvre le site.
The Claude website is open again in {0}. Close and reopen the browser. The Claude app was never touched.	Le site de Claude est de nouveau ouvert dans {0}. Fermez et rouvrez le navigateur. L’appli Claude n’a jamais été touchée.
The Claude website was not blocked by the Cleaner, so there was nothing to put back.	Le site de Claude n’avait pas été bloqué par le Cleaner, donc il n’y avait rien à remettre.
The Cleaner never removes exclusions. Yours stay exactly as they are.	Le Cleaner ne retire jamais d’exclusions. Les vôtres restent exactement comme elles sont.
The Copilot app	L’appli Copilot
The DRDirect Cleaner is not open, and this window does not know where it is kept.	Le Cleaner DRDirect n’est pas ouvert, et cette fenêtre ne sait pas où il se trouve.
The DRDirect Cleaner is not open. Open it from its shortcut.	Le Cleaner DRDirect n’est pas ouvert. Ouvrez-le depuis son raccourci.
The DRDirect Uninstaller Program was not found beside the Cleaner.	Le programme de désinstallation DRDirect n’a pas été trouvé à côté du Cleaner.
The DRDirect Uninstaller could not start:	Le désinstalleur DRDirect n’a pas pu démarrer :
The DRDirect Uninstaller needs a key.	Le désinstalleur DRDirect a besoin d’une clé.
The DRDirect folder is not where it should be, so nothing was removed.	Le dossier DRDirect n’est pas où il devrait être, donc rien n’a été retiré.
The Duplicate Finder is not included with this licence, and is not installed on this PC.	Le Duplicate Finder n’est pas inclus avec cette licence et n’est pas installé sur ce PC.
The Duplicate Finder is not included with this licence.	Le Duplicate Finder n’est pas inclus avec cette licence.
The Duplicate Finder is not included with this licence. Contact DRDirect for a code.	Le Duplicate Finder n’est pas inclus avec cette licence. Contactez DRDirect pour un code.
The Duplicate Finder is not included with this licence. Contact DRDirect to buy it.	Le Duplicate Finder n’est pas inclus avec cette licence. Contactez DRDirect pour l’acheter.
The Microsoft 365 Copilot app	L’appli Microsoft 365 Copilot
The PC could not be restarted from here: {0}	Le PC n’a pas pu être redémarré d’ici : {0}
The PC is kept awake until it is done. On a laptop, keep the lid open.{0}	Le PC reste éveillé jusqu’à la fin. Sur un portable, gardez l’écran ouvert.{0}
The Rescue USB app could not be downloaded right now, so the USB was not touched.	L’appli de la clé USB de secours n’a pas pu être téléchargée pour l’instant, donc la clé n’a pas été touchée.
The Rescue USB has no start-up menu to add Windows to.	La clé USB de secours n’a pas de menu de démarrage où ajouter Windows.
The Rescue USB is ready on drive {0}.	La clé USB de secours est prête sur le lecteur {0}.
The Rescue USB is ready. (Test mode: nothing was written.)	La clé USB de secours est prête. (Mode test : rien n’a été écrit.)
The Rescue app file '{0}' is missing on this PC. Check for updates in the Cleaner, then try again. Nothing was changed on the USB.	Le fichier « {0} » de l’appli de secours manque sur ce PC. Recherchez des mises à jour dans le Cleaner, puis réessayez. Rien n’a été changé sur la clé USB.
The Rescue part works as usual.	La partie secours fonctionne comme d’habitude.
The Rescue system could not be saved from the USB (robocopy code {0}). Nothing was changed.	Le système de secours n’a pas pu être enregistré depuis la clé USB (code robocopy {0}). Rien n’a été changé.
The Rescue system on the USB is not complete. Nothing was changed.	Le système de secours sur la clé USB n’est pas complet. Rien n’a été changé.
The USB holds {0} file(s), about {1}. Copy anything you want to keep first.	La clé USB contient {0} fichier(s), environ {1}. Copiez d’abord ce que vous voulez garder.
The USB is erased and formatted. Everything on it now will be deleted.{0}	La clé USB est effacée et formatée. Tout ce qui s’y trouve sera supprimé.{0}
The Windows ISO file was not found.	Le fichier ISO de Windows est introuvable.
The Windows component store is healthy. Nothing needed repairing.	Le magasin de composants de Windows est en bon état. Rien n’avait besoin d’être réparé.
The Windows firewall	Le pare-feu Windows
The Windows memory test has not been run on this PC yet (it is in Fix Windows). Only that test can prove RAM is fault-free.	Le test de mémoire de Windows n’a pas encore été fait sur ce PC (il est dans Réparer Windows). Seul ce test peut prouver que la RAM est sans défaut.
The Windows memory test is open. Choose "Restart now" or "Check for problems the next time I start my computer". Save your work first. The result appears after Windows starts again.	Le test de mémoire de Windows est ouvert. Choisissez « Redémarrer maintenant » ou « Rechercher les problèmes au prochain démarrage de l’ordinateur ». Enregistrez d’abord votre travail. Le résultat apparaît après le redémarrage de Windows.
The activation window could not be found in this copy. Contact DRDirect.	La fenêtre d’activation est introuvable dans cette copie. Contactez DRDirect.
The app	L’appli
The backup file is complete and not damaged.	Le fichier de sauvegarde est complet et non endommagé.
The backup has no partitions.	La sauvegarde n’a pas de partitions.
The backup may not fit on {0}: (about {1} needed, {2} free). Free some space or plug in a bigger drive.	La sauvegarde n’entrera peut-être pas sur {0}: (environ {1} nécessaires, {2} libres). Libérez de l’espace ou branchez un plus grand disque.
The browsers you picked will show "Managed by your organization" - that is what keeps their AI off. "Turn back on" removes it.	Les navigateurs choisis afficheront « Géré par votre organisation » - c’est ce qui garde leur IA désactivée. « Réactiver » l’enlève.
The check could not finish: {0}	La vérification n’a pas pu se terminer : {0}
The check failed: {0} is missing on the USB.	La vérification a échoué : {0} manque sur la clé USB.
The compatibility task is already off. Nothing was changed.	La tâche de compatibilité est déjà désactivée. Rien n’a été changé.
The compatibility task is already on. Nothing was changed.	La tâche de compatibilité est déjà active. Rien n’a été changé.
The compatibility task is now {0}.	La tâche de compatibilité est maintenant {0}.
The countdown has finished. Windows is restarting now.	Le compte à rebours est terminé. Windows redémarre maintenant.
The countdown has finished. Windows is shutting down now.	Le compte à rebours est terminé. Windows s’éteint maintenant.
The data does not fit. {0} holds {1} of data (plus {2} in the other partitions), and the target only has room for {3} on {0}. Use a bigger target drive.	Les données n’entrent pas. {0} contient {1} de données (plus {2} dans les autres partitions), et la cible n’a de place que pour {3} pour {0}. Utilisez un disque cible plus grand.
The download was not complete or was changed on the way. Nothing was changed on the USB. Please try again.	Le téléchargement n’était pas complet ou a été modifié en chemin. Rien n’a été changé sur la clé USB. Réessayez.
The downloaded file is not signed by Microsoft.	Le fichier téléchargé n’est pas signé par Microsoft.
The downloaded file was not signed by Microsoft, so it was deleted and NOT opened.	Le fichier téléchargé n’était pas signé par Microsoft, donc il a été supprimé et N’A PAS été ouvert.
The drive being copied is the slowest part.	Le disque copié est la partie la plus lente.
The drive has been copied.	Le disque a été copié.
The drive has been restored.	Le disque a été restauré.
The drive is smaller than the one the backup came from, and the backup fits: it is put back, and the main partition is then grown to fill the drive.	Le disque est plus petit que celui d’où vient la sauvegarde, et la sauvegarde entre : elle est remise, puis la partition principale est agrandie pour remplir le disque.
The drive or image ended earlier than expected.	Le disque ou la sauvegarde s’est terminé plus tôt que prévu.
The drive the image is saved on is the slowest part.	Le disque où la sauvegarde est enregistrée est la partie la plus lente.
The embedded maintenance engine could not be located beside the application.	Le moteur d’entretien intégré est introuvable à côté de l’application.
The fast engine could not be prepared for the Rescue system. Nothing was changed on the USB.	Le moteur rapide n’a pas pu être préparé pour le système de secours. Rien n’a été changé sur la clé USB.
The file name must end in .drimg	Le nom du fichier doit finir par .drimg
The firewall is off	Le pare-feu est désactivé
The free try covers the Safe scan. Contact DRDirect for a code to unlock the rest.	L’essai gratuit couvre l’analyse Sûre. Contactez DRDirect pour un code qui débloque le reste.
The full sweep. Cookies are never ticked, so nobody gets signed out.	Le grand ménage. Les témoins (cookies) ne sont jamais cochés, donc personne n’est déconnecté.
The hibernation file; Hibernate and Fast Startup stop until turned back on	Le fichier de veille prolongée ; la veille prolongée et le démarrage rapide s’arrêtent jusqu’à leur réactivation
The image cannot be saved on the drive you are copying. Choose a different drive.	La sauvegarde ne peut pas être enregistrée sur le disque que vous copiez. Choisissez un autre disque.
The image file is cut short.	Le fichier de sauvegarde est incomplet.
The image file is damaged (bad block at	Le fichier de sauvegarde est endommagé (bloc défectueux à
The image file is damaged (bad block at 0).	Le fichier de sauvegarde est endommagé (bloc défectueux à 0).
The image file is damaged (checksum does not match).	Le fichier de sauvegarde est endommagé (la somme de contrôle ne correspond pas).
The image file is damaged (size does not match).	Le fichier de sauvegarde est endommagé (la taille ne correspond pas).
The image file is damaged.	Le fichier de sauvegarde est endommagé.
The image file is stored on the drive you are restoring to. Copy it to another drive first.	Le fichier de sauvegarde est sur le disque que vous restaurez. Copiez-le d’abord sur un autre disque.
The installer has finished	L’installateur a terminé
The job is still running. Press Stop first, or wait until it is done.	Le travail est encore en cours. Appuyez d’abord sur Arrêter, ou attendez qu’il soit fini.
The last Windows memory test ({0}) found no errors.	Le dernier test de mémoire de Windows ({0}) n’a trouvé aucune erreur.
The last Windows memory test ({0}) reported a problem. Replace or reseat the RAM, and back up anything important.	Le dernier test de mémoire de Windows ({0}) a signalé un problème. Remplacez ou réinstallez la RAM, et sauvegardez tout ce qui est important.
The maintenance task ended without a final status.	La tâche d’entretien s’est terminée sans état final.
The memory check only looks. The Windows memory test needs a restart that Windows asks about, and this app never restarts the PC by itself.	La vérification de la mémoire ne fait que regarder. Le test de mémoire de Windows demande un redémarrage que Windows vous propose, et cette appli ne redémarre jamais le PC d’elle-même.
The name is too short to search for safely. Type the program's full name.	Le nom est trop court pour chercher sans risque. Tapez le nom complet du programme.
The name of the program you are installing:	Le nom du programme que vous installez :
The official {0} download page is open in the web browser. Download it and run the installer.	La page officielle de téléchargement de {0} est ouverte dans le navigateur. Téléchargez-le et lancez l’installateur.
The official {0} download page is open in the web browser. Download the app and run the installer.	La page officielle de téléchargement de {0} est ouverte dans le navigateur. Téléchargez l’appli et lancez l’installateur.
The operation had already moved on. It will stop at the end of this task.	L’opération était déjà passée à la suite. Elle s’arrêtera à la fin de cette tâche.
The partition table is not normal.	La table de partitions n’est pas normale.
The previous Windows installation used {0}; about {1} was freed.	L’ancienne installation de Windows prenait {0} ; environ {1} ont été libérés.
The processor is the slowest part (compressing and locking the data).	Le processeur est la partie la plus lente (compression et verrouillage des données).
The program "{0}" crashed or froze {1} times in the last 30 days.	Le programme « {0} » a planté ou figé {1} fois dans les 30 derniers jours.
The rescue file is missing. Nothing was changed.	Le fichier de secours manque. Rien n’a été changé.
The result is shown below. Nothing was changed on this PC.	Le résultat est affiché ci-dessous. Rien n’a été changé sur ce PC.
The safest steps only.	Seulement les étapes les plus sûres.
The scan was overdue. The Cleaner asked to run it and the customer chose not to. Nothing was scanned.	L’analyse était en retard. Le Cleaner a proposé de la faire et le client a refusé. Rien n’a été analysé.
The scan will pause when the step running now has finished. Press the button again to carry on without pausing.	L’analyse se mettra en pause quand l’étape en cours sera finie. Appuyez de nouveau sur le bouton pour continuer sans pause.
The source drive ended earlier than expected.	Le disque source s’est terminé plus tôt que prévu.
The source drive has no partitions.	Le disque source n’a pas de partitions.
The source drive's partition table is not normal.	La table de partitions du disque source n’est pas normale.
The target drive stopped accepting data.	Le disque cible n’accepte plus de données.
The target drive was only partly written. Run it again before using that drive.	Le disque cible n’a été écrit qu’en partie. Relancez-le avant d’utiliser ce disque.
The target is smaller, and the data fits: only the data is copied ({0} of {1}). {2} is made smaller to fit for the copy, then put back to its full size.	La cible est plus petite, et les données entrent : seules les données sont copiées ({0} sur {1}). {2} est réduit le temps de la copie, puis remis à sa pleine taille.
The target is too small. The source is {0} and the target is {1}.	La cible est trop petite. La source fait {0} et la cible fait {1}.
The taskbar did not come back by itself. Press Ctrl+Shift+Esc, choose Run new task, type explorer and press Enter.	La barre des tâches n’est pas revenue toute seule. Appuyez sur Ctrl+Maj+Échap, choisissez Exécuter une nouvelle tâche, tapez explorer et appuyez sur Entrée.
The two drives use different sector sizes, so the copy cannot be made smaller. Use a target as big as the source.	Les deux disques n’ont pas la même taille de secteur, donc la copie ne peut pas être réduite. Utilisez une cible aussi grande que la source.
The update contained no files this version can use.	La mise à jour ne contenait aucun fichier utilisable par cette version.
The update could not be installed: {0}	La mise à jour n’a pas pu être installée : {0}
The update did not finish. Nothing was changed.	La mise à jour n’a pas fini. Rien n’a été changé.
The update server returned something unreadable. Nothing was changed.	Le serveur de mise à jour a renvoyé quelque chose d’illisible. Rien n’a été changé.
The update was not signed by DRDirect and was refused.	La mise à jour n’était pas signée par DRDirect et a été refusée.
The updates could not be downloaded. Check that the internet is on.	Les mises à jour n’ont pas pu être téléchargées. Vérifiez qu’Internet fonctionne.
The window closed unexpectedly: {0}	La fenêtre s’est fermée de façon inattendue : {0}
The {0} biggest file(s) in your folders:	Les {0} plus gros fichier(s) de vos dossiers :
The {0} needs a key	{0} a besoin d’une clé
The {0} service could not be switched off: {1}	Le service {0} n’a pas pu être désactivé : {1}
The {0} start-up menu of the Rescue USB is not the usual one.	Le menu de démarrage {0} de la clé USB de secours n’est pas l’habituel.
Then, if this PC ever will not start, the same USB can run Windows Startup Repair or reinstall {0}.	Ainsi, si ce PC ne démarre plus un jour, la même clé USB pourra lancer la Réparation du démarrage de Windows ou réinstaller {0}.
There are more tools here	Il y a d’autres outils ici
There are no exclusions. Defender scans everything.	Il n’y a aucune exclusion. Defender analyse tout.
There are no reports to delete.	Il n’y a aucun rapport à supprimer.
There is a new update	Il y a une nouvelle mise à jour
There is no AI app or browser here that can be uninstalled.	Il n’y a ici aucune appli d’IA ni navigateur qui puisse être désinstallé.
There is no other drive to save the backup on. Plug in an external drive (USB), then come back to Secure.	Il n’y a aucun autre disque où enregistrer la sauvegarde. Branchez un disque externe (USB), puis revenez à Secure.
There is no previous Windows installation on this PC (Windows.old). Nothing was changed.	Il n’y a pas d’ancienne installation de Windows sur ce PC (Windows.old). Rien n’a été changé.
There is nothing to undo. A removal can only be undone for {0} hours.	Il n’y a rien à annuler. Un retrait ne peut être annulé que pendant {0} heures.
There was nothing to put back: the Cleaner has not changed any AI settings on this PC.	Il n’y avait rien à remettre : le Cleaner n’a changé aucun réglage d’IA sur ce PC.
There was nothing to restore: the Cleaner has not changed the Windows 11 ads and suggestions on this PC.	Il n’y avait rien à rétablir : le Cleaner n’a pas changé les publicités et suggestions de Windows 11 sur ce PC.
There was nothing to restore: the Cleaner has not changed the typing settings on this PC.	Il n’y avait rien à rétablir : le Cleaner n’a pas changé les réglages de saisie sur ce PC.
There was nothing to restore: the Cleaner has not turned off telemetry on this PC.	Il n’y avait rien à rétablir : le Cleaner n’a pas désactivé la télémétrie sur ce PC.
There were no old Windows Update backup folders on this PC.	Il n’y avait aucun ancien dossier de sauvegarde de Windows Update sur ce PC.
There were no older restore points to remove.	Il n’y avait aucun ancien point de restauration à retirer.
These are only listed. Nothing was changed or deleted - check each one yourself before removing it.	Ils sont seulement listés. Rien n’a été changé ni supprimé - vérifiez chacun vous-même avant de le retirer.
These checks only look at the PC and show what is using space or slowing it down. Nothing is changed or deleted.	Ces vérifications ne font que regarder le PC et montrer ce qui prend de la place ou le ralentit. Rien n’est changé ni supprimé.
These could let a virus hide. If you did not add them, remove them in Windows Security > Virus & threat protection > Manage settings > Exclusions:	Ils pourraient permettre à un virus de se cacher. Si vous ne les avez pas ajoutés, retirez-les dans Sécurité Windows > Protection contre les virus et menaces > Gérer les paramètres > Exclusions :
These problems should be checked by a technician.	Ces problèmes devraient être vérifiés par un technicien.
These programs are still running from the files being removed:	Ces programmes fonctionnent encore à partir des fichiers à retirer :
These {0} files will be moved to the Recycle Bin:	Ces {0} fichiers seront mis dans la Corbeille :
They go to the Recycle Bin, so you can restore any of them.	Ils vont dans la Corbeille, vous pouvez donc les récupérer.
This PC	Ce PC
This PC does not have the Rescue system yet. Clone & Backup makes it first, from Microsoft's free Windows ADK and Windows PE add-on (downloaded from Microsoft, needs the internet), then erases and formats the USB and makes the Rescue USB.	Ce PC n’a pas encore le système de secours. Copie et sauvegarde le crée d’abord, à partir du Windows ADK et du module Windows PE gratuits de Microsoft (téléchargés depuis Microsoft, il faut Internet), puis efface et formate la clé USB et crée la clé USB de secours.
This PC does not report any usable ID, so images cannot be locked to it.	Ce PC ne donne aucun identifiant utilisable, donc les sauvegardes ne peuvent pas y être verrouillées.
This PC is activated. Everything is unlocked.	Ce PC est activé. Tout est débloqué.
This PC runs Windows 11 version {0}. Microsoft stopped sending security updates for this version on {1}, so Windows Update can get stuck on old updates.	Ce PC a Windows 11 version {0}. Microsoft a cessé d’envoyer des mises à jour de sécurité pour cette version le {1}, donc Windows Update peut rester bloqué sur de vieilles mises à jour.
This backup cannot be put on a smaller drive: {0} Use a drive as big as the one it was made from.	Cette sauvegarde ne peut pas être mise sur un disque plus petit : {0} Utilisez un disque aussi grand que celui d’origine.
This backup does not fit on this drive. Its biggest partition is {0} and the drive is {1}. Make the backup again with Secure and answer Yes to "fit a smaller drive", or use a bigger drive.	Cette sauvegarde n’entre pas sur ce disque. Sa plus grande partition fait {0} et le disque fait {1}. Refaites la sauvegarde avec Secure en répondant Oui à « disque plus petit », ou utilisez un disque plus grand.
This backup was made by an older version and cannot be put on a smaller drive.	Cette sauvegarde a été faite par une ancienne version et ne peut pas être mise sur un disque plus petit.
This battery does not tell Windows how worn it is.	Cette pile n’indique pas à Windows son niveau d’usure.
This can take a few minutes. Please wait...	Ça peut prendre quelques minutes. Veuillez patienter...
This copy cannot be activated here. Contact DRDirect.	Cette copie ne peut pas être activée ici. Contactez DRDirect.
This copy has reached the end of its licence	Cette copie a atteint la fin de sa licence
This copy is activated. Enter a new code here to extend it.	Cette copie est activée. Entrez un nouveau code ici pour la prolonger.
This copy is activated. Nothing to do.	Cette copie est activée. Rien à faire.
This copy is not activated for this PC	Cette copie n’est pas activée pour ce PC
This copy of DRDirect PC Cleaner has been blocked. Please contact your software provider.	Cette copie de DRDirect Nettoyeur PC a été bloquée. Contactez votre fournisseur de logiciel.
This copy of DRDirect PC Cleaner needs attention. Please contact your software provider.	Cette copie de DRDirect Nettoyeur PC demande votre attention. Contactez votre fournisseur de logiciel.
This copy of the Duplicate Finder is not activated for this PC.	Cette copie du Duplicate Finder n’est pas activée pour ce PC.
This deletes the settings, reports, licence and the program file itself.	Ceci supprime les réglages, rapports, la licence et le fichier du programme lui-même.
This drive did not report a health status. That is normal for some external drives.	Ce disque n’a pas donné d’état de santé. C’est normal pour certains disques externes.
This drive has failed to read data {0} time(s) without being able to correct it. That is an early sign of a failing drive.	Ce disque n’a pas réussi à lire des données {0} fois sans pouvoir corriger. C’est un premier signe d’un disque qui lâche.
This drive has failed to write data {0} time(s) without being able to correct it. That is an early sign of a failing drive.	Ce disque n’a pas réussi à écrire des données {0} fois sans pouvoir corriger. C’est un premier signe d’un disque qui lâche.
This drive has logged {0} data error(s) of its own. That is an early sign of a failing drive.	Ce disque a noté lui-même {0} erreur(s) de données. C’est un premier signe d’un disque qui lâche.
This drive has used most of its rated write life. It still works, but plan to replace it.	Ce disque a utilisé la plus grande partie de sa durée d’écriture prévue. Il fonctionne encore, mais prévoyez de le remplacer.
This drive is too small. The image needs {0} and the drive is {1}.	Ce disque est trop petit. La sauvegarde a besoin de {0} et le disque fait {1}.
This file is part of DRDirect Duplicate Finder and cannot be opened on its own.	Ce fichier fait partie de DRDirect Duplicate Finder et ne peut pas être ouvert seul.
This file is part of DRDirect PC Cleaner and cannot be opened on its own.	Ce fichier fait partie de DRDirect Nettoyeur PC et ne peut pas être ouvert seul.
This image is locked to the PC that made it. It can only be opened on that PC.	Cette sauvegarde est verrouillée au PC qui l’a faite. Elle ne peut être ouverte que sur ce PC.
This is a DRDirect Rescue USB. It holds hidden boot files. Please do not change anything on it.	Ceci est une clé USB de secours DRDirect. Elle contient des fichiers de démarrage cachés. Ne changez rien dessus.
This is a RAID set. Windows sees the combined drive the RAID controller presents, not the disks behind it.	C’est un ensemble RAID. Windows voit le disque combiné présenté par le contrôleur RAID, pas les disques derrière.
This is a long clean-up. It can look stuck for a while, so please let it finish. Only tick it if you are ready to wait.	C’est un long nettoyage. Il peut sembler bloqué un moment, alors laissez-le finir. Cochez-le seulement si vous êtes prêt à attendre.
This is a long repair. It can look stuck for a while, so please let it finish. You can keep using the PC, but it may feel slower. Only tick it if you are ready to wait.	C’est une longue réparation. Elle peut sembler bloquée un moment, alors laissez-la finir. Vous pouvez continuer à utiliser le PC, mais il peut sembler plus lent. Cochez-la seulement si vous êtes prêt à attendre.
This is a long scan. It can sit at the same percentage for a while, so please let it finish. Only tick it if you are ready to wait.	C’est une longue analyse. Elle peut rester au même pourcentage un moment, alors laissez-la finir. Cochez-la seulement si vous êtes prêt à attendre.
This is not a DRDirect image file.	Ce n’est pas un fichier de sauvegarde DRDirect.
This is not an install record made by the DRDirect Uninstaller.	Ce n’est pas un relevé d’installation fait par le désinstalleur DRDirect.
This is only a reminder, and nothing is wrong with your files. Update PHP to 8.2.35, 8.3.36, 8.4.27 or 8.5.12 (or newer) when you can.	C’est seulement un rappel, et vos fichiers n’ont aucun problème. Mettez PHP à jour vers 8.2.35, 8.3.36, 8.4.27 ou 8.5.12 (ou plus récent) quand vous le pouvez.
This laptop is running on its battery.	Ce portable fonctionne sur sa pile.
This note is kept for good and cannot be deleted.	Cette note est gardée pour de bon et ne peut pas être supprimée.
This only happens once after an update and can take up to a minute. Please wait...	Cela n’arrive qu’une fois après une mise à jour et peut prendre jusqu’à une minute. Patientez...
This only removes the report files. It does not undo any maintenance that was already run.	Cela retire seulement les fichiers de rapport. Cela n’annule aucun entretien déjà fait.
This page switches off the AI built into Windows and your browsers. Nothing is deleted and every change can be undone. Start with "What AI is on this PC?", then use "Turn off all AI". To change just one thing, open "Show each item" at the bottom.	Cette page désactive l’IA intégrée à Windows et à vos navigateurs. Rien n’est supprimé et chaque changement peut être annulé. Commencez par « Quelle IA est sur ce PC ? », puis utilisez « Désactiver toute l’IA ». Pour changer une seule chose, ouvrez « Afficher chaque élément » en bas.
This program has no uninstaller. Use the Forced uninstaller to remove what is left of it.	Ce programme n’a pas de désinstalleur. Utilisez la désinstallation forcée pour retirer ce qui en reste.
This puts back every AI and browser setting the Cleaner changed on this PC, using the backups it saved.	Ceci remet chaque réglage d’IA et de navigateur que le Cleaner a changé sur ce PC, avec les copies qu’il a gardées.
This removes:	Ceci retire :
This runs 'winget upgrade --all' and updates every app winget can update on this PC.	Ceci lance « winget upgrade --all » et met à jour chaque appli que winget peut mettre à jour sur ce PC.
This task is not on this PC, so there is nothing to change.	Cette tâche n’est pas sur ce PC, donc il n’y a rien à changer.
This user	Cet utilisateur
This version of Windows does not offer the previous-installation cleanup, so Windows.old was left alone.	Cette version de Windows n’offre pas le nettoyage de l’ancienne installation, donc Windows.old n’a pas été touché.
This version of Windows does not provide the drive health information this check reads. Nothing was changed.	Cette version de Windows ne fournit pas les informations de santé des disques que cette vérification lit. Rien n’a été changé.
This will remove {0} files and {1} settings that "{2}" added.	Ceci retirera {0} fichiers et {1} paramètres que « {2} » a ajoutés.
This will run now:	Ceci va être fait maintenant :
This will uninstall ALL of these from this PC:	Ceci va désinstaller TOUT ceci de ce PC :
This wipes the crash reports and Windows event logs on THIS PC, so Reliability Monitor starts again with a clean chart.	Ceci efface les rapports de plantage et les journaux d’événements de Windows sur CE PC, pour que le Moniteur de fiabilité reparte avec un graphique propre.
Thumbnail cache	Cache des miniatures
Tick (or click on) one program in the list first.	Cochez (ou cliquez sur) un programme dans la liste d’abord.
Tick all	Tout cocher
Tick every item below, except the cookie item that signs you out	Cocher tous les éléments ci-dessous, sauf celui des témoins (cookies) qui vous déconnecte
Tick the apps you want to remove first.	Cochez d’abord les applications à retirer.
Tick the programs you want to remove in the list, then click here.	Cochez les programmes à retirer dans la liste, puis cliquez ici.
Tightening the bolts...	On resserre les boulons...
Time	Heure
Time taken: {0}	Durée : {0}
Time taken: {0} min {1} sec	Durée : {0} min {1} s
Time to clean. Do a Safe clean, or pick your own.	C’est le temps de nettoyer. Faites un nettoyage Sûr, ou choisissez le vôtre.
Tip: Windows is running from {0}, so it is copied while in use. For a perfect copy, start the PC from the Rescue USB.	Conseil : Windows tourne sur {0}, donc il est copié pendant qu’il sert. Pour une copie parfaite, démarrez le PC avec la clé USB de secours.
Tip: Windows is running from {0}, so the image is made while it is in use. For a perfect image, make it from the Rescue USB.	Conseil : Windows tourne sur {0}, donc la sauvegarde est faite pendant qu’il sert. Pour une sauvegarde parfaite, faites-la depuis la clé USB de secours.
Tip: remove the program with the normal Remove button first, then use this to clean up what is left.	Conseil : retirez d’abord le programme avec le bouton Retirer normal, puis utilisez ceci pour nettoyer ce qui reste.
To check those disks, open the RAID controller program (for example Intel Rapid Storage, MegaRAID or the motherboard RAID tool).	Pour vérifier ces disques, ouvrez le programme du contrôleur RAID (par exemple Intel Rapid Storage, MegaRAID ou l’outil RAID de la carte mère).
To make another Rescue USB, use the Rescue USB button in DRDirect Clone & Backup. Copying these files is not enough.	Pour créer une autre clé USB de secours, utilisez le bouton Clé USB de secours dans DRDirect Copie et sauvegarde. Copier ces fichiers ne suffit pas.
To make it fit, Windows first makes {0} smaller ({1} to {2}). Nothing is deleted. This can take a few minutes. When the copy is done, {3} is put back to its full size.{4}	Pour que ça entre, Windows réduit d’abord {0} ({1} à {2}). Rien n’est supprimé. Cela peut prendre quelques minutes. Après la copie, {3} est remis à sa pleine taille.{4}
To remove this program completely later, click "Remove tracked install" and choose this record:	Pour retirer complètement ce programme plus tard, cliquez sur « Retirer une installation suivie » et choisissez ce relevé :
To start a rescue, restart the PC from this USB. To use the app inside Windows, open DRDirect Clone & Backup.bat.	Pour lancer un secours, redémarrez le PC sur cette clé USB. Pour utiliser l’appli dans Windows, ouvrez DRDirect Clone & Backup.bat.
To turn any off, use Windows Settings > Apps > Startup. Nothing was changed.	Pour en désactiver, utilisez Paramètres Windows > Applications > Démarrage. Rien n’a été changé.
Today	Aujourd’hui
Too small:	Trop petite :
Total	Total
Total time it took:	Durée totale :
Total time it took: {0}:{1}:{2}	Durée totale : {0}:{1}:{2}
Total time:      {0} seconds	Durée totale :   {0} secondes
Total written so far: {0}.  Total read: {1}.	Total écrit jusqu’ici : {0}.  Total lu : {1}.
Trial - 1 day left	Essai - 1 jour restant
Trial - {0} days left	Essai - {0} jours restants
Trial ends today	L’essai finit aujourd’hui
Turn Hibernate back on	Réactiver la veille prolongée
Turn Hibernate off to free several GB, or back on	Désactiver la veille prolongée pour libérer plusieurs Go, ou la réactiver
Turn Windows 11 extras back on	Réactiver les extras de Windows 11
Turn back on	Réactiver
Turn everything back on	Tout réactiver
Turn off	Désactiver
Turn off Windows telemetry	Désactiver la télémétrie de Windows
Turn off all AI	Désactiver toute l’IA
Turn off all AI the Cleaner can switch off ({0} items)? Claude is left alone.	Désactiver toute l’IA que le Cleaner peut désactiver ({0} éléments) ? Claude n’est pas touché.
Turn off the Windows compatibility task	Désactiver la tâche de compatibilité de Windows
Turn protection back on	Réactiver la protection
Turn telemetry back on	Réactiver la télémétrie
Turn the compatibility task back on	Réactiver la tâche de compatibilité
Turn the raised 3D look of the Cleaner on or off	Activer ou désactiver l’effet 3D en relief du Cleaner
Turning it off and on again, in our heads...	On l’éteint et on le rallume, dans notre tête...
Turns every Windows and browser AI setting and website block on this page back on, exactly as it was before, and the "Managed by your organization" message goes away. Apps, and the switches in Gmail, Word and Edge, come back with their own "Reinstall" or "Turn back on" button.	Remet chaque réglage d’IA de Windows et des navigateurs et chaque blocage de site de cette page exactement comme avant, et le message « Géré par votre organisation » disparaît. Les applis, et les réglages de Gmail, Word et Edge, reviennent avec leur propre bouton « Réinstaller » ou « Réactiver ».
Turns off "Improve inking and typing" and typing personalization, so Windows stops collecting what you type and write to tune its suggestions. Your current settings are saved first, and "Restore typing settings" puts them back.	Désactive « Améliorer l’écriture manuscrite et la saisie » et la personnalisation de la saisie, pour que Windows arrête de recueillir ce que vous tapez et écrivez pour ajuster ses suggestions. Vos réglages actuels sont gardés d’abord, et « Rétablir les réglages de saisie » les remet.
Turns off Gemini in Chrome, the AI Mode button, "Help me write", and the AI tab and history features. Passwords, bookmarks and sign-ins are not touched. Chrome will show "Managed by your organization" while this is on.	Désactive Gemini dans Chrome, le bouton du mode IA, « Aide-moi à écrire » et les fonctions d’IA des onglets et de l’historique. Les mots de passe, favoris et connexions ne sont pas touchés. Chrome affichera « Géré par votre organisation » tant que c’est actif.
Turns off Hibernate and Fast Startup and deletes the hibernation file, which is usually 3 to 12 GB. Sleep keeps working. You can switch Hibernate back on with the row below.	Désactive la veille prolongée et le démarrage rapide et supprime le fichier de veille prolongée, qui fait souvent 3 à 12 Go. La mise en veille continue de fonctionner. Vous pouvez réactiver la veille prolongée avec la ligne ci-dessous.
Turns off Leo, the AI assistant built into Brave. Passwords, bookmarks and sign-ins are not touched. Brave will show "Managed by your organization" while this is on.	Désactive Leo, l’assistant d’IA intégré à Brave. Les mots de passe, favoris et connexions ne sont pas touchés. Brave affichera « Géré par votre organisation » tant que c’est actif.
Turns off the AI chatbot sidebar, AI link previews and AI tab groups. Passwords, bookmarks and sign-ins are not touched. Firefox settings will say the browser is managed by your organization while this is on.	Désactive le panneau de clavardage IA, les aperçus de liens IA et les groupes d’onglets IA. Les mots de passe, favoris et connexions ne sont pas touchés. Les paramètres de Firefox diront que le navigateur est géré par votre organisation tant que c’est actif.
Turns off the Copilot sidebar, Copilot reading the page, Copilot on the new tab page, and AI writing help. Passwords, bookmarks and sign-ins are not touched. Edge will show "Managed by your organization" while this is on.	Désactive le panneau Copilot, la lecture de la page par Copilot, Copilot sur la page Nouvel onglet et l’aide à l’écriture par IA. Les mots de passe, favoris et connexions ne sont pas touchés. Edge affichera « Géré par votre organisation » tant que c’est actif.
Turns the Windows pop-ups from Wand off, or back on. Wand itself keeps working normally.	Désactive ou réactive les fenêtres Windows de Wand. Wand continue de fonctionner normalement.
Type the program's name, pick its file or folder, or do both.	Tapez le nom du programme, choisissez son fichier ou son dossier, ou faites les deux.
Type: {0} in a USB dock or case	Type : {0} dans une station d’accueil ou un boîtier USB
Typing settings are back to how they were before the Cleaner changed them.	Les réglages de saisie sont revenus comme avant que le Cleaner les change.
UPDATE	MISE À JOUR
USB FLASH DRIVE	CLÉ USB
USB stick(s) big enough (8 GB or more):	Clé(s) USB assez grande(s) (8 Go ou plus) :
Unavailable	Non disponible
Unblock AI websites	Débloquer les sites d’IA
Unchecked	Non coché
Undo last removal	Annuler le dernier retrait
Uninstall	Désinstaller
Uninstall all AI	Désinstaller toute l’IA
Uninstall command	Commande de désinstallation
Uninstall command (you can change it before running it):	Commande de désinstallation (vous pouvez la changer avant de la lancer) :
Uninstall completely	Désinstaller complètement
Uninstall quietly	Désinstaller en silence
Uninstaller	Désinstalleur
Uninstaller missing	Désinstalleur manquant
Uninstaller name	Nom du désinstalleur
Uninstalls Brave from this PC.	Désinstalle Brave de ce PC.
Uninstalls Chrome from this PC. Bookmarks and passwords stay in your Google account.	Désinstalle Chrome de ce PC. Les favoris et mots de passe restent dans votre compte Google.
Uninstalls Firefox from this PC. Bookmarks and passwords stay in your Mozilla account.	Désinstalle Firefox de ce PC. Les favoris et mots de passe restent dans votre compte Mozilla.
Uninstalls the ChatGPT app. Chats saved in the ChatGPT account are not deleted, and the app can be installed again.	Désinstalle l’appli ChatGPT. Les conversations enregistrées dans le compte ChatGPT ne sont pas supprimées, et l’appli peut être réinstallée.
Uninstalls the Claude app. Chats saved in the Claude account are not deleted, and the app can be installed again.	Désinstalle l’appli Claude. Les conversations enregistrées dans le compte Claude ne sont pas supprimées, et l’appli peut être réinstallée.
Uninstalls the Microsoft 365 Copilot app (the Copilot chat and Office start page). Word, Excel, Outlook and your documents are not touched. It can be installed again from the Microsoft Store.	Désinstalle l’appli Microsoft 365 Copilot (le clavardage Copilot et la page d’accueil Office). Word, Excel, Outlook et vos documents ne sont pas touchés. Elle peut être réinstallée depuis le Microsoft Store.
Uninstalls the Microsoft Copilot app for every account on this PC. It can be installed again from the Microsoft Store.	Désinstalle l’appli Microsoft Copilot pour tous les comptes de ce PC. Elle peut être réinstallée depuis le Microsoft Store.
Unknown	Inconnu
Unknown maintenance task: {0}	Tâche d’entretien inconnue : {0}
Unregistered	Non enregistré
Unregistered application	Application non enregistrée
Unregistered applications	Applications non enregistrées
Unregistered scan:	Analyse des non enregistrés :
Unspecified	Non précisé
Untick all	Tout décocher
Untick every item below	Décocher tous les éléments ci-dessous
Unverified	Non vérifié
Unverified certificate	Certificat non vérifié
Up	Monter
Up to date	À jour
Update	Mise à jour
Update Cleanup	Nettoyage des mises à jour
Update Defender intelligence	Mettre à jour les définitions de Defender
Update all apps	Mettre à jour toutes les applis
Update every app with winget, in a colour PowerShell window	Mettre à jour chaque appli avec winget, dans une fenêtre PowerShell en couleur
Update failed: {0}	La mise à jour a échoué : {0}
Update my apps	Mettre à jour mes applis
Update the Cleaner	Mettre à jour le Cleaner
Update this program	Mettre à jour ce programme
Update {0} is available.	La mise à jour {0} est disponible.
Updated to {0}.	Mis à jour vers {0}.
Updated to {0}. Close and reopen this window to use it.	Mis à jour vers {0}. Fermez puis rouvrez cette fenêtre pour l’utiliser.
Updates are not available in this copy.	Les mises à jour ne sont pas offertes dans cette copie.
Updates available	Mises à jour disponibles
Updates the apps installed on this PC using Windows Package Manager (winget). Your files and settings are not touched.	Met à jour les applis installées sur ce PC avec le Gestionnaire de paquets Windows (winget). Vos fichiers et réglages ne sont pas touchés.
Updating apps in a colour PowerShell window. Close it when it says it has finished.	Mise à jour des applis dans une fenêtre PowerShell en couleur. Fermez-la quand elle dit qu’elle a fini.
Updating apps in a console window. Close it when it says it has finished.	Mise à jour des applis dans une fenêtre de console. Fermez-la quand elle dit qu’elle a fini.
Updating the Uninstaller	Mise à jour du désinstalleur
Upgrade to the newest Windows 11 now? The Cleaner downloads Microsoft's own Windows 11 Setup Wizard and starts it. Your files and programs are kept. It takes about an hour and the PC restarts a few times, so keep it plugged in.	Passer au plus récent Windows 11 maintenant ? Le Cleaner télécharge l’Assistant d’installation de Windows 11 de Microsoft et le lance. Vos fichiers et programmes sont gardés. Cela prend environ une heure et le PC redémarre quelques fois, alors gardez-le branché.
Use "Check for driver updates" above. This asks Microsoft what drivers are available for this PC and installs nothing.	Utilisez « Chercher des mises à jour de pilotes » plus haut. Cela demande à Microsoft quels pilotes sont disponibles pour ce PC et n’installe rien.
Use this folder	Utiliser ce dossier
Use this only for a program that is already gone. The entry is backed up first, so Undo can put it back.	Utilisez ceci seulement pour un programme déjà parti. L’entrée est sauvegardée d’abord, pour qu’Annuler puisse la remettre.
Valid	Valide
Value	Valeur
Verified	Vérifié
Verified certificate	Certificat vérifié
Version	Version
Version {0}	Version {0}
Version {0}  (you have {1})	Version {0}  (vous avez {1})
Version {0} is ready. Click here, then press Check for updates.	La version {0} est prête. Cliquez ici, puis appuyez sur Rechercher des mises à jour.
Version {0} is ready. Click to see what changed and install it.	La version {0} est prête. Cliquez pour voir ce qui a changé et l’installer.
Very good	Très bon
Video stream	Flux vidéo
Videos	Vidéos
View results	Voir les résultats
Virus	Virus
Virus protection is off	La protection antivirus est désactivée
Virus protection: Microsoft Defender real-time protection is OFF.	Protection antivirus : la protection en temps réel de Microsoft Defender est DÉSACTIVÉE.
Virus protection: Microsoft Defender real-time protection is on.	Protection antivirus : la protection en temps réel de Microsoft Defender est active.
Virus protection: no active antivirus was found on this PC.	Protection antivirus : aucun antivirus actif n’a été trouvé sur ce PC.
Virus protection: {0} is protecting this PC.	Protection antivirus : {0} protège ce PC.
Voice recording	Enregistrement vocal
Vulnerable	Vulnérable
WARNING - Rescue USB	AVERTISSEMENT - Clé USB de secours
WAV audio	Audio WAV
WINDOWS HEALTH	SANTÉ DE WINDOWS
WMA audio	Audio WMA
WMV video	Vidéo WMV
Wait for it to finish, then try again. Starting another now would cancel the progress you can see.	Attendez la fin, puis réessayez. En lancer un autre maintenant annulerait la progression en cours.
Waiting	En attente
Waiting for another Windows repair to finish first…	Attente de la fin d’une autre réparation Windows…
Waiting for programs to close	En attente de la fermeture des programmes
Waiting for the drive to be read	Attente de la lecture du disque
Waiting for the file to be written	Attente de l’écriture du fichier
Wand pop-ups	Fenêtres de Wand
Wand pop-ups are now turned off.	Les fenêtres de Wand sont maintenant désactivées.
Wand pop-ups are turned back on.	Les fenêtres de Wand sont réactivées.
Wand still works normally. Messages inside the Wand window itself are not affected.	Wand fonctionne toujours normalement. Les messages dans la fenêtre de Wand ne changent pas.
Warning	Avertissement
Web and Bing results are now off in Start search. Sign out and back in for it to take effect. "Turn back on" removes it.	Les résultats Web et Bing sont maintenant désactivés dans la recherche du menu Démarrer. Déconnectez-vous et reconnectez-vous pour que ça s’applique. « Réactiver » l’enlève.
Web and Bing results in Start search: {0}	Résultats Web et Bing dans la recherche Démarrer : {0}
WebM video	Vidéo WebM
WebP image	Image WebP
Well-known junk programs: none found.	Programmes indésirables connus : aucun trouvé.
What AI is on this PC?	Quelle IA est sur ce PC ?
What Advanced does	Ce que fait Avancé
What Medium does	Ce que fait Moyen
What Safe mode does	Ce que fait le mode Sûr
What do you want to do?	Que voulez-vous faire ?
What is inside this PC, and where there is room to improve it. Nothing here is changed or installed.	Ce qu’il y a dans ce PC, et où il peut être amélioré. Rien n’est changé ni installé ici.
What is on the USB now will be replaced. It starts this PC only.	Ce qui est sur la clé USB sera remplacé. Elle démarre seulement ce PC.
What is on {0} now will be replaced by the copy.	Ce qui est sur {0} sera remplacé par la copie.
What is on {0} now will be replaced.	Ce qui est sur {0} sera remplacé.
What is on {0} now will be replaced.{1}	Ce qui est sur {0} sera remplacé.{1}
What to do: clean the dust out of the fans, and keep the vents clear.	Quoi faire : nettoyez la poussière des ventilateurs et gardez les grilles d’aération dégagées.
What to do: make sure the power cable is pushed in firmly at both ends. If it keeps happening, the power supply may need checking.	Quoi faire : vérifiez que le câble d’alimentation est bien enfoncé aux deux bouts. Si ça continue, l’alimentation devra peut-être être vérifiée.
What to do: run "Check my RAM" and "Check my drives". If they keep coming back, have the PC looked at.	Quoi faire : lancez « Vérifier ma RAM » et « Vérifier mes disques ». Si ça revient, faites examiner le PC.
What to do: run "Check my RAM" and "Fix Windows". If it keeps happening, have the PC looked at.	Quoi faire : lancez « Vérifier ma RAM » et « Réparer Windows ». Si ça continue, faites examiner le PC.
What to do: run "Fix Windows" (Windows Update repair), then restart and check for updates again.	Quoi faire : lancez « Réparer Windows » (réparation de Windows Update), puis redémarrez et recherchez de nouveau les mises à jour.
What to do: switch the PC off and blow the dust out of the fans with compressed air.	Quoi faire : éteignez le PC et soufflez la poussière des ventilateurs avec de l’air comprimé.
What to do: update that program, or uninstall it and install it again.	Quoi faire : mettez ce programme à jour, ou désinstallez-le et réinstallez-le.
Whatever you last copied	Ce que vous avez copié en dernier
When Notepad starts	Au démarrage du Bloc-notes
When everything has finished, Windows needs to restart or shut down. Choose below which, and when. You get a countdown first, and you can cancel it or go sooner.	Quand tout est fini, Windows doit redémarrer ou s’éteindre. Choisissez ci-dessous lequel, et quand. Un compte à rebours s’affiche d’abord, et vous pouvez l’annuler ou devancer.
When should Windows restart or shut down after the clean?	Quand Windows doit-il redémarrer ou s’éteindre après le nettoyage ?
When the clean-up finishes, restart Windows:	À la fin du nettoyage, redémarrer Windows :
When the window opens	À l’ouverture de la fenêtre
When you open Notepad, you get a clean, empty page. Old notes will not pop up anymore. Your saved files are not touched.	Quand vous ouvrez le Bloc-notes, vous avez une page vide et propre. Les anciennes notes ne réapparaîtront plus. Vos fichiers enregistrés ne sont pas touchés.
Whispering encouragement to your PC...	On murmure des encouragements à votre PC...
Why your {0}: drive needs space	Pourquoi votre disque {0}: a besoin d’espace
Window closed	Fenêtre fermée
Window opening	Ouverture de la fenêtre
Windows 11 ads and suggestions are back to how they were before the Cleaner changed them.	Les publicités et suggestions de Windows 11 sont revenues comme avant que le Cleaner les change.
Windows 11 ads and suggestions are off. Sign out and back in to see the full effect. Your previous settings were saved; "Turn Windows 11 extras back on" puts them back.	Les publicités et suggestions de Windows 11 sont désactivées. Déconnectez-vous et reconnectez-vous pour voir tout l’effet. Vos anciens réglages ont été gardés ; « Réactiver les extras de Windows 11 » les remet.
Windows 11: turn off ads and suggestions	Windows 11 : désactiver les publicités et suggestions
Windows Defender history log	Historique de Windows Defender
Windows Disk Cleanup	Nettoyage de disque de Windows
Windows Disk Cleanup finished with exit code {0}.	Le Nettoyage de disque de Windows a fini avec le code de sortie {0}.
Windows Disk Cleanup stopped doing anything for {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed. Restarting the PC usually clears this.	Le Nettoyage de disque de Windows n’a rien fait pendant {0} minutes, donc le Cleaner l’a fermé et a continué le reste de l’analyse. Rien n’a été abîmé. Redémarrer le PC règle généralement ça.
Windows Disk Cleanup was already open on this PC, so the Cleaner did not start a second one. Close Disk Cleanup and run this step again.	Le Nettoyage de disque de Windows était déjà ouvert sur ce PC, donc le Cleaner n’en a pas lancé un deuxième. Fermez le Nettoyage de disque et relancez cette étape.
Windows Disk Cleanup was still running after {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed.	Le Nettoyage de disque de Windows tournait encore après {0} minutes, donc le Cleaner l’a fermé et a continué le reste de l’analyse. Rien n’a été abîmé.
Windows Error Reporting queue	File d’attente du Rapport d’erreurs Windows
Windows Event Logs	Journaux d’événements Windows
Windows ISO file (*.iso)|*.iso	Fichier ISO de Windows (*.iso)|*.iso
Windows Search: turn off web and Bing results	Recherche Windows : désactiver les résultats Web et Bing
Windows Search: turn web and Bing results back on	Recherche Windows : réactiver les résultats Web et Bing
Windows Store apps	Applications du Windows Store
Windows Store apps...	Applications du Windows Store...
Windows Update could not be started: {0}	Windows Update n’a pas pu être lancé : {0}
Windows Update could not finish:	Windows Update n’a pas pu finir :
Windows Update download cache	Cache de téléchargement de Windows Update
Windows Update is busy or waiting for a restart, so its download cache was left alone. Try again after restarting.	Windows Update est occupé ou attend un redémarrage, donc son cache de téléchargement n’a pas été touché. Réessayez après avoir redémarré.
Windows Update needs a look	Windows Update est à vérifier
Windows Update repair	Réparation de Windows Update
Windows Update repair was skipped because it already ran within the last 30 days.	La réparation de Windows Update a été sautée car elle a déjà été faite dans les 30 derniers jours.
Windows Update: automatic updates are turned off by a policy setting. The Cleaner does not change policies.	Windows Update : les mises à jour automatiques sont désactivées par une stratégie. Le Cleaner ne change pas les stratégies.
Windows Update: on, but the last update was installed {0} days ago. Open Settings > Windows Update and install what is waiting.	Windows Update : actif, mais la dernière mise à jour a été installée il y a {0} jours. Ouvrez Paramètres > Windows Update et installez ce qui attend.
Windows Update: on.	Windows Update : actif.
Windows Update: on. Last update installed {0}.	Windows Update : actif. Dernière mise à jour installée {0}.
Windows Update: switched OFF, so this PC is not getting security fixes.	Windows Update : DÉSACTIVÉ, donc ce PC ne reçoit pas les correctifs de sécurité.
Windows already saved a restore point in the last day, so it did not make another. That one still protects this PC.	Windows a déjà créé un point de restauration dans la dernière journée, donc il n’en a pas fait d’autre. Celui-là protège toujours ce PC.
Windows and application temporary folders	Dossiers temporaires de Windows et des applications
Windows cannot make {0} small enough for the target. The smallest it allows now is {1}, and the target has room for {2}. Some Windows files that cannot be moved (often the page file or hibernation file) sit far into the drive. Nothing was copied and nothing was changed.	Windows ne peut pas réduire {0} assez pour la cible. Le minimum qu’il permet maintenant est {1}, et la cible a de la place pour {2}. Certains fichiers Windows qui ne peuvent pas être déplacés (souvent le fichier d’échange ou de veille prolongée) sont loin dans le disque. Rien n’a été copié ni changé.
Windows cannot tell whether a newer BIOS exists. Check the manufacturer support page for the board above.	Windows ne peut pas savoir s’il existe un BIOS plus récent. Vérifiez la page de soutien du fabricant pour la carte mère ci-dessus.
Windows could not be copied in parts (DISM code {0}).	Windows n’a pas pu être copié en plusieurs parties (code DISM {0}).
Windows could not be prepared (DISM code {0}).	Windows n’a pas pu être préparé (code DISM {0}).
Windows could not download the files it needs to repair itself ({0}). Check the internet connection and that Windows Update works, then run {1} again.	Windows n’a pas pu télécharger les fichiers dont il a besoin pour se réparer ({0}). Vérifiez la connexion Internet et que Windows Update fonctionne, puis relancez {1}.
Windows could not reach the update service. Check the internet connection and try again.	Windows n’a pas pu joindre le service de mise à jour. Vérifiez la connexion Internet et réessayez.
Windows could not run System File Checker right now. Restart the PC and run it again.	Windows n’a pas pu lancer le Vérificateur des fichiers système pour l’instant. Redémarrez le PC et relancez-le.
Windows could not turn Hibernate off (exit code {0}).	Windows n’a pas pu désactiver la veille prolongée (code de sortie {0}).
Windows could not turn Hibernate on (exit code {0}).	Windows n’a pas pu activer la veille prolongée (code de sortie {0}).
Windows did not answer. Try again in a moment.	Windows n’a pas répondu. Réessayez dans un moment.
Windows did not list the memory sticks. Some PCs hide this.	Windows n’a pas listé les barrettes de mémoire. Certains PC cachent cette information.
Windows did not make {0} small enough. Nothing was copied.	Windows n’a pas assez réduit {0}. Rien n’a été copié.
Windows did not provide a Local AppData folder.	Windows n’a pas fourni de dossier AppData local.
Windows did not return any hardware details on this PC.	Windows n’a donné aucun détail sur le matériel de ce PC.
Windows does not allow Edge to be uninstalled.	Windows ne permet pas de désinstaller Edge.
Windows does not allow Edge to be uninstalled. Use "Turn off" for its AI instead.	Windows ne permet pas de désinstaller Edge. Utilisez plutôt « Désactiver » pour son IA.
Windows does not let Edge be uninstalled. Turn its AI off instead.	Windows ne permet pas de désinstaller Edge. Désactivez plutôt son IA.
Windows found damage in its component store and repaired it. Restart the PC to finish.	Windows a trouvé des dommages dans son magasin de composants et les a réparés. Redémarrez le PC pour terminer.
Windows has a repair waiting for a restart, so System File Checker cannot run yet. Restart the PC and run it again.	Windows a une réparation qui attend un redémarrage, donc le Vérificateur des fichiers système ne peut pas encore tourner. Redémarrez le PC et relancez-le.
Windows has an update or repair waiting for a restart ({0}). Restart the PC and run {1} again.	Windows a une mise à jour ou une réparation qui attend un redémarrage ({0}). Redémarrez le PC et relancez {1}.
Windows has been running for {0} day(s) {1} hour(s).	Windows tourne depuis {0} jour(s) {1} heure(s).
Windows has recorded no memory hardware errors in the last 30 days.	Windows n’a noté aucune erreur matérielle de mémoire dans les 30 derniers jours.
Windows install or repair	Installation ou réparation de Windows
Windows installed	Windows installé
Windows is making {0} smaller for the backup. This can take a few minutes - please wait...	Windows réduit {0} pour la sauvegarde. Cela peut prendre quelques minutes - patientez...
Windows is making {0} smaller so the copy fits. This can take a few minutes - please wait...	Windows réduit {0} pour que la copie entre. Cela peut prendre quelques minutes - patientez...
Windows is running from the drive you chose to copy onto, so it cannot be overwritten from inside Windows.	Windows tourne sur le disque choisi pour recevoir la copie, donc il ne peut pas être écrasé depuis Windows.
Windows is running from this drive, so it cannot be overwritten from inside Windows. Restore it from the rescue USB instead.	Windows tourne sur ce disque, donc il ne peut pas être écrasé depuis Windows. Restaurez-le plutôt depuis la clé USB de secours.
Windows is up to date. Nothing to install.	Windows est à jour. Rien à installer.
Windows needs room to breathe. A drive that is nearly full stops working properly, and without free space things start to go wrong. If it stays this full:	Windows a besoin d’espace pour respirer. Un disque presque plein ne fonctionne plus bien, et sans espace libre les problèmes commencent. S’il reste aussi plein :
Windows no longer collects typing and handwriting to tune its suggestions. Your previous settings were saved; "Restore typing settings" puts them back.	Windows ne recueille plus la saisie et l’écriture manuscrite pour ajuster ses suggestions. Vos anciens réglages ont été gardés ; « Rétablir les réglages de saisie » les remet.
Windows noted {0} hardware hiccup(s) in the last 30 days.	Windows a noté {0} petit(s) problème(s) matériel(s) dans les 30 derniers jours.
Windows only shares temperature, life left, age and power-on counts with an administrator. Open the Cleaner as administrator to see them.	Windows ne partage la température, la vie restante, l’âge et le nombre de mises sous tension qu’avec un administrateur. Ouvrez le Cleaner en administrateur pour les voir.
Windows ransomware protection (Controlled folder access) is on, so it will stop the DRDirect Uninstaller from removing leftovers in folders like Documents and Desktop.	La protection contre les rançongiciels de Windows (Accès contrôlé aux dossiers) est active : elle empêchera le désinstalleur DRDirect de retirer les restes dans des dossiers comme Documents et Bureau.
Windows recorded {0} hardware error(s) mentioning memory in the last 30 days. That can mean faulty or badly seated RAM. Run the "Memory test" in Fix Windows to check it properly.	Windows a noté {0} erreur(s) matérielle(s) liée(s) à la mémoire dans les 30 derniers jours. Cela peut vouloir dire de la RAM défectueuse ou mal installée. Lancez le « Test de la mémoire » dans Réparer Windows pour bien la vérifier.
Windows repairs are separate from cleanup. Creating a restore point is recommended before repair operations.	Les réparations de Windows sont séparées du nettoyage. Il est conseillé de créer un point de restauration avant les réparations.
Windows reports this drive as "{0}". Back up anything important on it now and have the drive replaced.	Windows indique ce disque comme « {0} ». Sauvegardez maintenant tout ce qui est important dessus et faites remplacer le disque.
Windows reports this drive as healthy.	Windows indique que ce disque est en bonne santé.
Windows reports this drive status as: {0}.	Windows indique l’état de ce disque : {0}.
Windows restart scheduled for 5 seconds. Save any remaining work now.	Redémarrage de Windows prévu dans 5 secondes. Enregistrez maintenant le travail qui reste.
Windows shut down scheduled for 5 seconds. Save any remaining work now.	Arrêt de Windows prévu dans 5 secondes. Enregistrez maintenant le travail qui reste.
Windows still has this task in its old state. It is protected, and this PC would not let it be changed. Nothing else was affected.	Windows garde cette tâche dans son ancien état. Elle est protégée, et ce PC n’a pas permis de la changer. Rien d’autre n’a été touché.
Windows stopped and restarted on its own {0} time(s) in the last 30 days.	Windows s’est arrêté et redémarré tout seul {0} fois dans les 30 derniers jours.
Windows telemetry is off: {0} service(s) and {1} scheduled task(s) switched off, and the data-collection policies set (Windows, Edge, Chrome, Brave, Firefox, NVIDIA, Office). Your previous settings were saved; "Turn telemetry back on" puts them back.	La télémétrie de Windows est désactivée : {0} service(s) et {1} tâche(s) planifiée(s) désactivé(s), et les stratégies de collecte de données réglées (Windows, Edge, Chrome, Brave, Firefox, NVIDIA, Office). Vos anciens réglages ont été gardés ; « Réactiver la télémétrie » les remet.
Windows temporary files	Fichiers temporaires de Windows
Windows took too long to save a restore point, so the Cleaner stopped waiting and carried on. Nothing was changed by this step.	Windows a pris trop de temps à créer un point de restauration, donc le Cleaner a arrêté d’attendre et a continué. Rien n’a été changé par cette étape.
Windows updates	Mises à jour Windows
Windows was NOT added:	Windows N’A PAS été ajouté :
Windows will restart in {0} to finish the repairs. Save your work. Click Restart now to go sooner, or Restart later to cancel.	Windows va redémarrer dans {0} pour finir les réparations. Enregistrez votre travail. Cliquez sur Redémarrer maintenant pour devancer, ou Redémarrer plus tard pour annuler.
Windows will shut down in {0} because the clean is done. Save your work. Click Shut down now to go sooner, or Cancel shut down to stop it.	Windows va s’éteindre dans {0} car le nettoyage est fini. Enregistrez votre travail. Cliquez sur Éteindre maintenant pour devancer, ou Annuler l’arrêt pour l’arrêter.
Windows would not let go of {0} because the Cleaner is not running as administrator. Close it and open it with Run as administrator.	Windows n’a pas voulu libérer {0} car le Cleaner ne tourne pas en administrateur. Fermez-le et ouvrez-le avec Exécuter en tant qu’administrateur.
Windows would not let go of {0}. Close File Explorer windows and run it again.	Windows n’a pas voulu libérer {0}. Fermez les fenêtres de l’Explorateur de fichiers et relancez-le.
Windows would not switch off {0} item(s): {1}. Windows protects some of its own tasks; the rest of the list is done.	Windows n’a pas voulu désactiver {0} élément(s) : {1}. Windows protège certaines de ses propres tâches ; le reste de la liste est fait.
Windows' own Windows Update does the work, in a separate window that shows each update.	C’est le Windows Update de Windows qui fait le travail, dans une fenêtre séparée qui montre chaque mise à jour.
Windows: put Recall back	Windows : remettre Recall
Windows: remove the Copilot app	Windows : retirer l’appli Copilot
Windows: remove the Microsoft 365 Copilot app	Windows : retirer l’appli Microsoft 365 Copilot
Windows: turn Recall and the AI in Paint and Notepad back on	Windows : réactiver Recall et l’IA dans Paint et le Bloc-notes
Windows: turn off Recall and AI in Paint and Notepad	Windows : désactiver Recall et l’IA dans Paint et le Bloc-notes
Windows: uninstall Recall completely	Windows : désinstaller complètement Recall
Wipes free space on SSD and NVMe drives; files you keep are not touched	Nettoie l’espace libre des disques SSD et NVMe ; les fichiers gardés ne sont pas touchés
Word and Excel: turn Copilot back on	Word et Excel : réactiver Copilot
Word and Excel: turn off Copilot	Word et Excel : désactiver Copilot
Word document	Document Word
Word is not installed on this PC. Nothing was opened.	Word n’est pas installé sur ce PC. Rien n’a été ouvert.
Word is opening. Click File > Options > Copilot, tick Enable Copilot and click OK, then close and reopen Word. Do the same in Excel and PowerPoint.	Word s’ouvre. Cliquez sur Fichier > Options > Copilot, cochez Activer Copilot et cliquez sur OK, puis fermez et rouvrez Word. Faites pareil dans Excel et PowerPoint.
Word is opening. Click File > Options > Copilot, untick Enable Copilot and click OK, then close and reopen Word. Do the same in Excel and PowerPoint.	Word s’ouvre. Cliquez sur Fichier > Options > Copilot, décochez Activer Copilot et cliquez sur OK, puis fermez et rouvrez Word. Faites pareil dans Excel et PowerPoint.
Writing the image file	Écriture du fichier de sauvegarde
X days left	X jours restants
YOU MAKE THE LAST CLICK	VOUS FAITES LE DERNIER CLIC
YOU WILL BE SIGNED OUT of every website. Before you tick it, make sure you have ALL the details to get back in: your email accounts, your Google account, your Microsoft and Apple accounts, and every other password you use.	VOUS SEREZ DÉCONNECTÉ de tous les sites Web. Avant de cocher, assurez-vous d’avoir TOUS les renseignements pour vous reconnecter : vos comptes courriel, votre compte Google, vos comptes Microsoft et Apple, et tous vos autres mots de passe.
Yes	Oui
Yes below to open Clean my PC and clear junk files, then use Find large files, or move photos and videos to another drive. Try to keep at least 20% of the drive free.	Oui ci-dessous pour ouvrir Nettoyer mon PC et vider les fichiers inutiles, puis utilisez Trouver les gros fichiers, ou déplacez photos et vidéos sur un autre disque. Essayez de garder au moins 20 % du disque libre.
Yes, go ahead with	Oui, allez-y avec
Yes, review and run	Oui, vérifier et lancer
Yes: Windows makes {0} smaller just for the backup (this can take a few minutes, nothing is deleted), and puts it back to its full size when the backup is done.	Oui : Windows réduit {0} seulement pour la sauvegarde (cela peut prendre quelques minutes, rien n’est supprimé), et le remet à sa pleine taille après la sauvegarde.
Yesterday	Hier
You are still running the version you have.	Vous gardez la version que vous avez.
You are up to date.	Vous êtes à jour.
You can keep using the PC. If an update needs a restart, the window says so - nothing restarts by itself.	Vous pouvez continuer à utiliser le PC. Si une mise à jour demande un redémarrage, la fenêtre le dit - rien ne redémarre tout seul.
You can still restart sooner, or cancel the restart, from the progress page.	Vous pouvez encore redémarrer plus tôt, ou annuler le redémarrage, depuis la page de progression.
You do not have a Rescue USB yet. Make one now and keep it somewhere safe.	Vous n’avez pas encore de clé USB de secours. Créez-en une maintenant et gardez-la en lieu sûr.
You saved 0 bytes	Vous avez économisé 0 octet
You saved {0}	Vous avez économisé {0}
Your PC got too warm and slowed itself down {0} times in the last 30 days.	Votre PC a trop chauffé et a ralenti de lui-même {0} fois dans les 30 derniers jours.
Your PC is running hot right now ({0} C).	Votre PC chauffe en ce moment ({0} °C).
Your PC turned off by itself {0} times in the last 30 days.	Votre PC s’est éteint tout seul {0} fois dans les 30 derniers jours.
Your PC will {0} in 60 seconds.	Votre PC va {0} dans 60 secondes.
Your Windows {0} scan is overdue. It was last done: {1}.	Votre analyse {0} de Windows est en retard. Dernière fois : {1}.
Your choice: one click uninstalls every AI app and browser listed below that can be removed. Claude is always left alone, and Edge cannot be removed by Windows. You are asked to confirm first.	À vous de choisir : un clic désinstalle chaque appli d’IA et navigateur listé ci-dessous qui peut être retiré. Claude n’est jamais touché, et Windows ne permet pas de retirer Edge. On vous demande de confirmer d’abord.
Your last Rescue USB was made on {0} ({1}).	Votre dernière clé USB de secours a été créée le {0} ({1}).
Your own files and any duplicates you kept are not touched, and neither is the DRDirect PC Cleaner. Your Duplicate Finder licence is kept unless you tick the box below.	Vos fichiers et les doublons que vous avez gardés ne sont pas touchés, ni DRDirect Nettoyeur PC. Votre licence du Duplicate Finder est gardée sauf si vous cochez la case ci-dessous.
Your own files, browsers and logins are not touched. Your reports, licence and the Uninstaller's safe copies are kept unless you tick the box below.	Vos fichiers, navigateurs et connexions ne sont pas touchés. Vos rapports, votre licence et les copies de sécurité du désinstalleur sont gardés sauf si vous cochez la case ci-dessous.
Your recent changes	Vos changements récents
Your {0}: drive is {1}% full	Votre disque {0}: est plein à {1} %
Your {0}: drive is {1}% full ({2}).	Votre disque {0}: est plein à {1} % ({2}).
Zip archive	Archive Zip
Zoom is not installed on this PC. Nothing was opened.	Zoom n’est pas installé sur ce PC. Rien n’a été ouvert.
Zoom is opening. Click Settings (the gear, bottom left) > General, scroll to AI and click Manage, and tick the features you want back on.	Zoom s’ouvre. Cliquez sur Paramètres (l’engrenage, en bas à gauche) > Général, descendez jusqu’à IA et cliquez sur Gérer, puis cochez les fonctions que vous voulez réactiver.
Zoom: turn AI Companion back on	Zoom : réactiver AI Companion
Zoom: turn off AI Companion	Zoom : désactiver AI Companion
[Windows drive]	[disque Windows]
_Basic operations	_Opérations de base
_Quick filters	_Filtres rapides
a Windows program that malware often hides behind	un programme Windows derrière lequel les logiciels malveillants se cachent souvent
a file type programs and scripts use	un type de fichier utilisé par les programmes et les scripts
a whole drive or a system folder	un disque entier ou un dossier système
all done	tout est fait
and	et
are both inside	sont tous les deux inclus
at least 8 GB	au moins 8 Go
back on	réactivé
cannot check	impossible de vérifier
cleanup jobs done	tâches de nettoyage faites
close these programs	fermer ces programmes
could not open:	n’a pas pu ouvrir :
every file type - the most thorough, and the slowest	tous les types de fichiers - le plus complet, et le plus lent
everything off	tout désactivé
first, then run this again. Nothing was erased.	d’abord, puis relancez ceci. Rien n’a été effacé.
for life	à vie
iCloud cache	Cache d’iCloud
less than a day	moins d’un jour
less than an hour ago	il y a moins d’une heure
more than 10 years	plus de 10 ans
nd window	e fenêtre
never scanned	jamais analysé
no file system	aucun système de fichiers
no letter	pas de lettre
no time limit	sans limite de temps
normal hard drive speed	vitesse normale d’un disque dur
not installed	non installé
not responding	ne répond pas
nothing to do	rien à faire
on this PC.	sur ce PC.
one after the other	un après l’autre
only looks	regarde seulement
only one window	une seule fenêtre
partition {0}	partition {0}
please wait	patientez
put it back	la remettre
quietly, without asking for each one	en silence, sans demander pour chacun
restart	redémarrer
roughly {0} more month(s)	environ {0} mois de plus
roughly {0} more year(s)	environ {0} an(s) de plus
security and privacy	sécurité et confidentialité
showed no progress for {0} minutes	n’a pas avancé pendant {0} minutes
shut down	s’éteindre
slow (old hard drive, eMMC or USB)	lent (vieux disque dur, eMMC ou USB)
st window	re fenêtre
stayed at {0}% for {1} minutes	est resté à {0} % pendant {1} minutes
switched off	désactivé
switched on	activé
the Duplicate Finder	le Duplicate Finder
the USB	la clé USB
the Uninstaller	le désinstalleur
the cleaning	le nettoyage
to clean up your PC  →  3 Choices.	pour nettoyer votre PC  →  3 choix.
today	aujourd’hui
today, {0}	aujourd’hui, {0}
too old, no official fix - move to a newer PHP	trop vieux, pas de correctif officiel - passez à un PHP plus récent
turn back on	réactiver
until {0}	jusqu’au {0}
update ready	mise à jour prête
version not recognised - check it yourself	version non reconnue - vérifiez vous-même
waiting its turn	attend son tour
was still not finished after {0} minutes	n’était toujours pas fini après {0} minutes
winget (Windows Package Manager) is not installed on this PC.	winget (Gestionnaire de paquets Windows) n’est pas installé sur ce PC.
winget is installed.	winget est installé.
winget is not installed, so apps were not updated.	winget n’est pas installé, donc les applis n’ont pas été mises à jour.
worn - it runs out sooner than when new	usée - elle se vide plus vite qu’à l’état neuf
worn out - consider replacing the battery	très usée - pensez à remplacer la pile
yesterday	hier
yesterday, {0}	hier, {0}
your Windows drive	votre disque Windows
{0}   Please do not remove the USB.   Running for {1}	{0}   Ne retirez pas la clé USB.   En cours depuis {1}
{0}  ({1} free)	{0}  ({1} libres)
{0} - due in	{0} - prévu dans
{0} - next in	{0} - prochaine dans
{0} - no model name reported, see the motherboard below	{0} - aucun nom de modèle indiqué, voir la carte mère ci-dessous
{0} - over a year old	{0} - plus d’un an
{0} - over two years old	{0} - plus de deux ans
{0} - overdue by	{0} - en retard de
{0} - room to add more	{0} - de la place pour en ajouter
{0} AI item(s) are on or installed. Pick "Turn off" for them on the AI Remover page. Nothing was changed.	{0} élément(s) d’IA actif(s) ou installé(s). Choisissez « Désactiver » pour eux dans la page de retrait de l’IA. Rien n’a été changé.
{0} AI item(s) still on - pick "Turn off" for them on this page.	{0} élément(s) d’IA encore actif(s) - choisissez « Désactiver » pour eux sur cette page.
{0} Defender exclusion(s) configured	{0} exclusion(s) de Defender réglée(s)
{0} GB at {1} MHz	{0} Go à {1} MHz
{0} IDENTICAL COPIES  -  {1} each	{0} COPIES IDENTIQUES  -  {1} chacune
{0} PHP install(s) found:	{0} installation(s) de PHP trouvée(s) :
{0} Windows update(s) failed to install and have not installed since:	{0} mise(s) à jour de Windows n’ont pas pu s’installer et ne se sont pas installées depuis :
{0} built-in AI: {1}	IA intégrée de {0} : {1}
{0} can be reclaimed across {1} set{2}.	{0} peuvent être récupérés dans {1} groupe(s).
{0} check{1} finished. Nothing was changed on this PC.	{0} vérification(s) terminée(s). Rien n’a été changé sur ce PC.
{0} cloud files were included in this scan. Any that were online-only had to be downloaded to be compared.	{0} fichiers infonuagiques ont été inclus dans cette analyse. Ceux qui étaient en ligne seulement ont dû être téléchargés pour être comparés.
{0} cloud files were skipped - they are not stored on this PC, so checking them would download every one. Tick 'Include OneDrive / Google Drive / iCloud files' above to compare them anyway.	{0} fichiers infonuagiques ont été ignorés - ils ne sont pas sur ce PC, et les vérifier les téléchargerait tous. Cochez « Inclure les fichiers OneDrive / Google Drive / iCloud » plus haut pour les comparer quand même.
{0} could not be confirmed as Microsoft's, so it was not run. Nothing was changed on the USB.	{0} n’a pas pu être confirmé comme venant de Microsoft, donc il n’a pas été lancé. Rien n’a été changé sur la clé USB.
{0} could not be removed: {1}	{0} n’a pas pu être retiré : {1}
{0} could not be switched on: {1}	{0} n’a pas pu être activé : {1}
{0} could not be uninstalled: {1}	{0} n’a pas pu être désinstallé : {1}
{0} could not run: {1}	{0} n’a pas pu être lancé : {1}
{0} days	{0} jours
{0} days ago	il y a {0} jours
{0} did not report a result. It was most likely stopped before it finished.	{0} n’a pas donné de résultat. Il a sans doute été arrêté avant la fin.
{0} did nothing{1} for {2} minutes (no processor or disk work), so the Cleaner stopped it. Windows was most likely busy with an update or waiting for a restart. Restart the PC, let Windows Update finish, then run it again. Nothing was changed.	{0} n’a rien fait{1} pendant {2} minutes (aucun travail du processeur ou du disque), donc le Cleaner l’a arrêté. Windows était sans doute occupé par une mise à jour ou attendait un redémarrage. Redémarrez le PC, laissez Windows Update finir, puis relancez-le. Rien n’a été changé.
{0} driver update(s) are available for this PC.	{0} mise(s) à jour de pilotes disponible(s) pour ce PC.
{0} drives report a problem	{0} disques signalent un problème
{0} duplicate sets found  -  {1} files ticked  -  {2} will be freed	{0} groupes de doublons trouvés  -  {1} fichiers cochés  -  {2} seront libérés
{0} duplicate {1} moved to the Recycle Bin. One copy of each was kept.	{0} doublon(s) mis dans la Corbeille. Une copie de chacun a été gardée.
{0} entry(s) in the Run box	{0} entrée(s) dans la boîte Exécuter
{0} file types - much faster than scanning everything	{0} types de fichiers - beaucoup plus rapide que de tout analyser
{0} finished with error {1}.	{0} a fini avec l’erreur {1}.
{0} finished with exit code {1}.	{0} a fini avec le code de sortie {1}.
{0} finished.	{0} a fini.
{0} finished. Restart the PC to complete it.	{0} a fini. Redémarrez le PC pour terminer.
{0} free on {1}:	{0} libres sur {1}:
{0} has a forced setting: {1} = {2}	{0} a un réglage forcé : {1} = {2}
{0} has an extension that cannot be removed: {1}	{0} a une extension qui ne peut pas être retirée : {1}
{0} has been removed from this PC.	{0} a été retiré de ce PC.
{0} has no silent uninstaller: Settings > Apps > Installed apps > {1} > Uninstall.	{0} n’a pas de désinstallation silencieuse : Paramètres > Applications > Applications installées > {1} > Désinstaller.
{0} has to be removed by hand: Settings > Apps > Installed apps > {1} > Uninstall.	{0} doit être retiré à la main : Paramètres > Applications > Applications installées > {1} > Désinstaller.
{0} has to be uninstalled by hand: Settings > Apps > Installed apps.	{0} doit être désinstallé à la main : Paramètres > Applications > Applications installées.
{0} holds {1} on a {2} partition.	{0} contient {1} sur une partition de {2}.
{0} hours	{0} heures
{0} hours ago	il y a {0} heures
{0} install or repair is on the USB too.	L’installation ou la réparation de {0} est aussi sur la clé USB.
{0} is almost full	{0} est presque plein
{0} is back on.	{0} est réactivé.
{0} is not installed on this PC. Install the {1} app for Windows and sign in, then reopen the Duplicate Finder. Signing in on the website is not enough - the app is what puts the files on this PC.	{0} n’est pas installé sur ce PC. Installez l’application {1} pour Windows et connectez-vous, puis rouvrez le Duplicate Finder. Se connecter sur le site Web ne suffit pas - c’est l’application qui met les fichiers sur ce PC.
{0} is not installed on this PC. Nothing was changed.	{0} n’est pas installé sur ce PC. Rien n’a été changé.
{0} is not set - nothing was deleted.	{0} n’est pas défini - rien n’a été supprimé.
{0} is not set up on this PC, so there was nothing to clear.	{0} n’est pas installé sur ce PC, donc il n’y avait rien à vider.
{0} is not signed in, so AI websites were not blocked there. Sign in to {1} first, then run this again.	{0} n’est pas connecté, donc les sites d’IA n’y ont pas été bloqués. Connectez-vous d’abord à {1}, puis relancez ceci.
{0} is not signed in, so its AI model was not deleted. Sign in to {1} first, then run this again.	{0} n’est pas connecté, donc son modèle d’IA n’a pas été supprimé. Connectez-vous d’abord à {1}, puis relancez ceci.
{0} is not signed in, so nothing was changed. Sign in to {1} first, then run this again.	{0} n’est pas connecté, donc rien n’a été changé. Connectez-vous d’abord à {1}, puis relancez ceci.
{0} is not signed in, so the Claude website was not blocked there. Sign in to {1} first, then run this again.	{0} n’est pas connecté, donc le site de Claude n’y a pas été bloqué. Connectez-vous d’abord à {1}, puis relancez ceci.
{0} is not signed in. {1} Then click Check again.	{0} n’est pas connecté. {1} Puis cliquez sur Revérifier.
{0} is open in the Microsoft Store. Click Get or Install.	{0} est ouvert dans le Microsoft Store. Cliquez sur Obtenir ou Installer.
{0} is still installed. Close it and run this again, or use Settings > Apps > Installed apps.	{0} est encore installé. Fermez-le et relancez ceci, ou utilisez Paramètres > Applications > Applications installées.
{0} is still installed. Close it if it is open and run this again, or remove it in Settings > Apps > Installed apps.	{0} est encore installé. Fermez-le s’il est ouvert et relancez ceci, ou retirez-le dans Paramètres > Applications > Applications installées.
{0} is still off. It may be controlled by a policy or by another program.	{0} est toujours désactivé. Il est peut-être contrôlé par une stratégie ou un autre programme.
{0} is still running; nothing was removed.	{0} tourne encore ; rien n’a été retiré.
{0} items could not be put back.	{0} éléments n’ont pas pu être remis en place.
{0} items could not be removed (they may be in use). Restart the PC and run the Forced uninstaller again to finish them.	{0} éléments n’ont pas pu être retirés (ils sont peut-être utilisés). Redémarrez le PC et relancez la désinstallation forcée pour les finir.
{0} items could not be removed, for example {1}	{0} éléments n’ont pas pu être retirés, par exemple {1}
{0} location(s)	{0} emplacement(s)
{0} min left	{0} min restantes
{0} never - overdue	{0} jamais - en retard
{0} of these notes were removed from the Cleaning history.	{0} de ces notes ont été retirées de l’historique des nettoyages.
{0} of {1}   -   {2}/s   -   running for {3}	{0} sur {1}   -   {2}/s   -   en cours depuis {3}
{0} on the source drive is still smaller than before. To give it its space back: Disk Management, right-click {0}, Extend Volume. ({1})	{0} sur le disque source est encore plus petit qu’avant. Pour lui redonner son espace : Gestion des disques, clic droit sur {0}, Étendre le volume. ({1})
{0} past search(es)	{0} recherche(s) passée(s)
{0} program(s) start with Windows:	{0} programme(s) démarrent avec Windows :
{0} programs	{0} programmes
{0} refused	{0} refusée
{0} refused - ignored for {1}	{0} refusée - ignorée pendant {1}
{0} refused - never scanned	{0} refusée - jamais analysé
{0} remembered program name(s)	{0} nom(s) de programme mémorisé(s)
{0} report(s) could not be deleted. They may be open in another program.	{0} rapport(s) n’ont pas pu être supprimés. Ils sont peut-être ouverts dans un autre programme.
{0} reported exit code {1}.	{0} a donné le code de sortie {1}.
{0} requires administrator access.	{0} demande l’accès administrateur.
{0} selected	{0} sélectionné(s)
{0} selected here, {1} in total	{0} sélectionné(s) ici, {1} en tout
{0} selected task(s) finished.	{0} tâche(s) choisie(s) terminée(s).
{0} skipped in Safe Mode.	{0} ignoré en mode sans échec.
{0} task{1} finished. Your PC has been cleaned up.	{0} tâche(s) terminée(s). Votre PC a été nettoyé.
{0} temporary item(s) removed.	{0} élément(s) temporaire(s) retiré(s).
{0} thing(s) could be improved. Nothing was changed on this PC.	{0} chose(s) pourraient être améliorée(s). Rien n’a été changé sur ce PC.
{0} thing(s) need attention. Nothing was changed.	{0} chose(s) demandent votre attention. Rien n’a été changé.
{0} thing(s) need attention. Tick "Turn protection back on" to fix them. Nothing was changed.	{0} chose(s) demandent votre attention. Cochez « Réactiver la protection » pour les régler. Rien n’a été changé.
{0} things need attention	{0} choses demandent votre attention
{0} uninstallers in total, {1} GB	{0} désinstalleurs au total, {1} Go
{0} was removed, but these could not be deleted. You can delete them yourself:	{0} a été retiré, mais ceci n’a pas pu être supprimé. Vous pouvez le supprimer vous-même :
{0} was removed. Its "Reinstall" button brings it back.	{0} a été retiré. Son bouton « Réinstaller » le ramène.
{0} was still not finished after {1} minutes, so the Cleaner stopped it. Restart the PC, let Windows Update finish, then run it again.	{0} n’était toujours pas fini après {1} minutes, donc le Cleaner l’a arrêté. Redémarrez le PC, laissez Windows Update finir, puis relancez-le.
{0} was uninstalled.	{0} a été désinstallé.
{0} was uninstalled. Its "Reinstall" button brings it back.	{0} a été désinstallé. Son bouton « Réinstaller » le ramène.
{0}% of its original capacity	{0} % de sa capacité d’origine
{0}% of telemetry is turned off ({1} of {2} switches). Restart Windows so it all takes effect.	{0} % de la télémétrie est désactivée ({1} réglages sur {2}). Redémarrez Windows pour que tout s’applique.
{0}, {1} charge cycles	{0}, {1} cycles de charge
{0}: getting ready…	{0} : préparation…
{0}X  -  fast	{0}X  -  rapide
{0}X  -  gentle (the PC stays responsive)	{0}X  -  doux (le PC reste réactif)
{0}X  -  very fast (every CPU thread)	{0}X  -  très rapide (tous les fils du processeur)
↗  Open Edge to change it	↗  Ouvrir Edge pour le changer
↗  Open Edge to change it back	↗  Ouvrir Edge pour le remettre
↗  Open Edge to hide it	↗  Ouvrir Edge pour le cacher
↗  Open Edge to show it	↗  Ouvrir Edge pour l’afficher
↗  Open Word to turn off	↗  Ouvrir Word pour désactiver
↗  Open Word to turn on	↗  Ouvrir Word pour activer
↩  Undo last removal	↩  Annuler le dernier retrait
↩  Undo last removal  ({0})	↩  Annuler le dernier retrait  ({0})
↺  Turn all back on	↺  Tout réactiver
↺  Undo all AI changes	↺  Annuler tous les changements d’IA
↻  Check again	↻  Revérifier
⇄   Clone & Backup	⇄   Copie et sauvegarde
⊘   Switch On or Off AI	⊘   Activer ou désactiver l’IA
⌂   Dashboard	⌂   Tableau de bord
⌂  Back to the Cleaner	⌂  Retour au Cleaner
⌕  Check now	⌕  Vérifier maintenant
⏭️  PowerShell 7 - already current, kept as it is	⏭️  PowerShell 7 - déjà à jour, gardé tel quel
⏭️  {0} - installed by its own installer, so it updates itself. Nothing to uninstall, kept current one	⏭️  {0} - installé par son propre installateur, il se met donc à jour lui-même. Rien à désinstaller, version actuelle gardée
⏭️  {0} - installed from the Microsoft Store, so the Store updates it. Nothing to do	⏭️  {0} - installé depuis le Microsoft Store, c’est donc le Store qui le met à jour. Rien à faire
⏭️  {0} - newer version does not apply to this PC, kept current one	⏭️  {0} - la nouvelle version ne s’applique pas à ce PC, version actuelle gardée
⏭️  {0} - not needed on this PC	⏭️  {0} - pas nécessaire sur ce PC
⏭️  {0} - version {1} is already installed, winget just has not caught up	⏭️  {0} - la version {1} est déjà installée, winget n’est simplement pas à jour
⏰ PowerShell 7 timed out after {0}m - skipped	⏰ PowerShell 7 a dépassé le délai après {0} min - sauté
⏰ {0} timed out after {1}m - skipped	⏰ {0} a dépassé le délai après {1} min - sauté
⏱ Check here first!  Every time, to see how long it takes	⏱ Vérifiez ici d’abord ! Chaque fois, voyez le temps qu’il faut
▤   About my PC	▤   À propos de mon PC
▦   Check my RAM	▦   Vérifier ma RAM
▰   Check my drives	▰   Vérifier mes disques
▲   Back to the top	▲   Retour en haut
▲   More above	▲   Plus haut
▶  Check it	▶  Le vérifier
▶  Make a new Rescue USB	▶  Créer une nouvelle clé USB de secours
▶  Make the Rescue USB	▶  Créer la clé USB de secours
▶  Put it back	▶  Le remettre
▶  Save the backup	▶  Enregistrer la sauvegarde
▶  Start the copy	▶  Lancer la copie
▼   More below	▼   Plus bas
▼   More tools below	▼   Plus d’outils plus bas
◈   Speed and space	◈   Vitesse et espace
○  Standard user session	○  Session d’utilisateur standard
●  Administrator session	●  Session d’administrateur
●  Protected mode	●  Mode protégé
◐   Maintenance progress	◐   Progression de l’entretien
◷   Cleaning history	◷   Historique
☐  Clear my ticks	☐  Effacer mes coches
☑  Tick all	☑  Tout cocher
☾   Hibernate	☾   Veille prolongée
⚒   Fix Windows 10/11	⚒   Réparer Windows 10/11
⚠  Broken programs	⚠  Programmes brisés
⚠  SIGNS YOU OUT	⚠  VOUS DÉCONNECTE
⚡   Check power and heat	⚡   Vérifier l’alimentation et la chaleur
⚡  Remove quietly	⚡  Retirer en silence
⚡  Uninstall quietly	⚡  Désinstaller en silence
⛨   Downloading the tool...	⛨   Téléchargement de l’outil...
⛨   Full scan only	⛨   Analyse complète seulement
⛨   Smart App Control	⛨   Contrôle intelligent des applications
⛨   Windows Update	⛨   Windows Update
⛨   Windows repair USB	⛨   Clé USB de réparation Windows
✅ PowerShell 7 is now installed through winget and up to date	✅ PowerShell 7 est maintenant installé avec winget et à jour
✅ no problems	✅ aucun problème
✅ {0} upgraded	✅ {0} mis à jour
✓  Settings changes can be undone.   ✓  Files and passwords stay safe unless you tick them.	✓  Les changements de réglages peuvent être annulés.   ✓  Les fichiers et mots de passe restent protégés, sauf si vous les cochez.
✓  Turn back on	✓  Réactiver
✔  Check this backup now	✔  Vérifier cette sauvegarde maintenant
✔  You are all done!	✔  C’est terminé !
✕  Turn off	✕  Désactiver
✕  Turn off all AI	✕  Désactiver toute l’IA
✦   Clean my PC	✦   Nettoyer mon PC
⟳  Reload uninstallers	⟳  Recharger les désinstalleurs
⧉   Find duplicate files	⧉   Trouver les fichiers en double
⬅  Back to simple view	⬅  Retour à la vue simple
⬆  Windows updates	⬆  Mises à jour Windows
⭳   Update my apps	⭳   Mettre à jour mes applis
＋  Show all tools	＋  Afficher tous les outils
－  Show fewer tools	－  Afficher moins d’outils
🎉 Done in {0}s	🎉 Fait en {0} s
💥 PowerShell 7 failed (exit code {0})	💥 PowerShell 7 a échoué (code de sortie {0})
💥 winget not found. Install "App Installer" from the Microsoft Store.	💥 winget introuvable. Installez « Programme d’installation d’application » depuis le Microsoft Store.
💥 {0} could not be installed (exit code {1})	💥 {0} n’a pas pu être installé (code de sortie {1})
💥 {0} failed (exit code {1})	💥 {0} a échoué (code de sortie {1})
💥 {0} problems	💥 {0} problèmes
💪  Forced uninstaller	💪  Désinstallation forcée
📁  Remove from a folder	📁  Retirer depuis un dossier
📄  Properties	📄  Propriétés
📦 {0} packages to upgrade:	📦 {0} paquets à mettre à jour :
🔄  Refresh the list	🔄  Actualiser la liste
🔎 Checking for upgrades...	🔎 Recherche des mises à jour...
🔑  Activate this product	🔑  Activer ce produit
🔔  Allow Wand pop-ups	🔔  Permettre les fenêtres de Wand
🔕  Stop Wand pop-ups	🔕  Bloquer les fenêtres de Wand
🔧  Show advanced options	🔧  Afficher les options avancées
🗑  Remove selected programs	🗑  Retirer les programmes choisis
🗑  Uninstall	🗑  Désinstaller
🗑  Uninstall all AI	🗑  Désinstaller toute l’IA
🗑  Uninstall completely	🗑  Désinstaller complètement
😎 Everything is already up to date!	😎 Tout est déjà à jour !
🛠  Advanced removal	🛠  Retrait avancé
🧰 {0} is not installed - installing it...	🧰 {0} n’est pas installé - installation...
🧰 {0} was not installed through winget - bringing it under winget...	🧰 {0} n’a pas été installé avec winget - passage sous winget...
🧹  Remove tracked install	🧹  Retirer une installation suivie
🪟  Windows Store apps	🪟  Applications du Windows Store
'@
# Spanish (Latin American, Dec 2026): one "English<TAB>Spanish" pair per line, same rules as the French table.
$script:DRLangDataEs = @'
"DRDirect Clone & Backup is done. Your PC will {0} in 60 seconds."	"DRDirect Clonar y respaldar terminó. Su PC va a {0} en 60 segundos."
"Turn everything back on" is also picked, so it runs last and undoes the AI settings you turned off. Pick one or the other.	"Volver a activar todo" también está elegido, así que se ejecuta al final y deshace los ajustes de IA que usted desactivó. Elija uno o el otro.
'Show available updates' only lists what is out of date. 'Update all apps' runs winget upgrade --all after you confirm. Progress is shown in a console window.	'Mostrar actualizaciones disponibles' solo enumera lo que está desactualizado. 'Actualizar todas las aplicaciones' ejecuta winget upgrade --all después de que usted confirme. El avance se muestra en una ventana de consola.
'{0}' did not match its published checksum and was discarded.	'{0}' no coincidía con su suma de comprobación publicada y se descartó.
(3 choices)	(3 opciones)
(Test mode: nothing is read or written. This only shows the animation.)	(Modo de prueba: no se lee ni se escribe nada. Esto solo muestra la animación.)
(becomes the Rescue USB)	(se convierte en la USB de rescate)
(every block is tested)	(se prueba cada bloque)
(from the Rescue USB {0})	(desde la USB de rescate {0})
(gets the copy)	(recibe la copia)
(gets the image back)	(recibe la imagen de vuelta)
(made first on this PC, from Microsoft's downloads)	(se hace primero en esta PC, con las descargas de Microsoft)
(one file, opens only on this PC)	(un solo archivo, se abre solo en esta PC)
(only read, nothing changes)	(solo se lee, no cambia nada)
(starts this PC without Windows)	(inicia esta PC sin Windows)
(the dock or case hides it)	(la base o la caja lo oculta)
(what you saved before)	(lo que guardó antes)
(you choose)	(usted elige)
, {0} could not be erased	, no se pudo borrar {0}
-  Do not unplug the USB stick or turn off the PC while it is being made.	-  No desconecte la memoria USB ni apague la PC mientras se está haciendo.
-  Only USB sticks are offered. Your Windows drive and other drives inside the PC are never touched.	-  Solo se ofrecen memorias USB. Nunca se toca su disco de Windows ni los otros discos de dentro de la PC.
-  Use an empty USB stick, or copy anything you want to keep off it first.	-  Use una memoria USB vacía, o copie antes lo que quiera conservar.
-  Windows drive	-  Disco de Windows
-  {0} could not be removed (in use or protected)	-  No se pudo quitar {0} (en uso o protegido)
-  {0} skipped as Windows or program files	-  Se omitió {0} por ser de Windows o de programas
- In bad cases Windows may have trouble starting.	- En casos graves, Windows puede tener problemas para arrancar.
- No description was published for this version.	- No se publicó ninguna descripción para esta versión.
- The PC gets slower, and programs can freeze or crash.	- La PC se pone más lenta, y los programas pueden congelarse o cerrarse solos.
- The program: {0}	- El programa: {0}
- Windows updates can fail to install, so the PC misses security fixes.	- Las actualizaciones de Windows pueden fallar al instalarse, y la PC se queda sin los arreglos de seguridad.
- YOU COULD LOSE DATA: files you are saving can fail to save or be damaged, and a crash while the drive is full can lose work you have not saved.	- PODRÍA PERDER DATOS: los archivos que está guardando pueden no guardarse o dañarse, y un fallo con el disco lleno puede hacerle perder el trabajo que no ha guardado.
- now on	- ahora activado
... (output truncated)	... (salida recortada)
...and {0} more	...y {0} más
0 bytes	0 bytes
0 selected	0 seleccionados
1 day	1 día
1 day left	Queda 1 día
1 days ago	hace 1 día
1 hour	1 hora
1 min to start	1 min para empezar
1 thing needs attention	1 cosa necesita atención
1.  Performance Monitor  -  live line graphs	1.  Monitor de rendimiento  -  gráficas de líneas en vivo
1.  Pick the USB stick	1.  Elija la memoria USB
1.  Pick the backup file	1.  Elija el archivo de copia de seguridad
1.  Pick the backup file to check	1.  Elija el archivo de copia de seguridad que quiere revisar
1.  Pick the drive to copy	1.  Elija el disco que quiere copiar
1.  Pick the drive to save	1.  Elija el disco que quiere guardar
1. Accept Microsoft's licence terms.	1. Acepte los términos de licencia de Microsoft.
100 KB (recommended)	100 KB (recomendado)
14 days left	Quedan 14 días
1st window	1.ª ventana
2.  Pick the drive that gets the copy	2.  Elija el disco que recibe la copia
2.  Pick the drive to put it back on	2.  Elija el disco donde se vuelve a poner
2.  Resource Monitor  -  what is slowing the PC down	2.  Monitor de recursos  -  qué está poniendo lenta la PC
2.  Where the backup goes (picked for you - Browse only to change it)	2.  Dónde va la copia de seguridad (ya elegido para usted - use Examinar solo para cambiarlo)
2.  Yes, make the Rescue USB on {0}	2.  Sí, hacer la USB de rescate en {0}
2.  Yes, make the Rescue system, erase and format {0} and make the Rescue USB	2.  Sí, hacer el sistema de rescate, borrar y formatear {0} y hacer la USB de rescate
2. Choose USB flash drive.	2. Elija la unidad flash USB.
2nd window	2.ª ventana
3.  Reliability Monitor  -  day-by-day crash chart	3.  Monitor de confiabilidad  -  gráfica de fallos día por día
3.  Yes, put it back on {0}	3.  Sí, volver a ponerlo en {0}
3.  Yes, put the copy on {0}	3.  Sí, poner la copia en {0}
3. Pick your USB stick.	3. Elija su memoria USB.
3D look	Aspecto 3D
4.  Health report  -  60-second check, warnings at the top	4.  Informe de salud  -  revisión de 60 segundos, avisos arriba
5.  Reset Reliability Monitor...	5.  Restablecer el Monitor de confiabilidad...
A MUCH DEEPER, BETTER CLEANING. It reduces how much companies and websites can track and check up on what you do on this PC.	UNA LIMPIEZA MUCHO MÁS PROFUNDA Y MEJOR. Reduce lo que las empresas y los sitios web pueden rastrear y vigilar de lo que usted hace en esta PC.
A PHP program on this PC has a known security gap that has a free fix.	Un programa PHP de esta PC tiene una falla de seguridad conocida que tiene un arreglo gratis.
A Windows restore point is saved first when possible, and the Cleaner keeps backups of the settings it changes. Your files, passwords and logins are not touched.	Primero se guarda un punto de restauración de Windows cuando es posible, y el Cleaner guarda copias de los ajustes que cambia. Sus archivos, contraseñas e inicios de sesión no se tocan.
A Windows restore point was saved before any change.	Se guardó un punto de restauración de Windows antes de cualquier cambio.
A chosen drive is no longer there.	Un disco elegido ya no está.
A deep drive test is a long test. Windows keeps running, but the PC may feel slower. Only tick it if you are ready to wait.	Una prueba a fondo del disco es una prueba larga. Windows sigue funcionando, pero la PC puede sentirse más lenta. Márquela solo si está listo para esperar.
A drive reports a problem	Un disco informa de un problema
A new version of DRDirect PC Cleaner is ready	Hay una nueva versión de DRDirect PC Cleaner lista
A partition does not fit on the target drive, so nothing was copied.	Una partición no cabe en el disco de destino, así que no se copió nada.
A partition would land on an uneven place on the target, so nothing was copied.	Una partición quedaría en un lugar desigual del destino, así que no se copió nada.
A proxy server is switched on: {0}. Normal at some workplaces, but spyware also uses this to watch your traffic.	Hay un servidor proxy activado: {0}. Es normal en algunos trabajos, pero los programas espía también lo usan para vigilar su tráfico.
A restart is a good idea.	Es buena idea reiniciar.
A restart is needed to finish. Click Restart now when you are ready. Windows will not restart by itself.	Hace falta reiniciar para terminar. Haga clic en Reiniciar ahora cuando esté listo. Windows no se reiniciará solo.
A restart is waiting to finish installing updates.	Hay un reinicio pendiente para terminar de instalar actualizaciones.
A restart is waiting to finish updates	Hay un reinicio pendiente para terminar las actualizaciones
A search is still running.	Todavía hay una búsqueda en curso.
A separate program. Contact DRDirect for a copy.	Un programa aparte. Pida una copia a DRDirect.
AAC audio	Audio AAC
ADVANCED SCAN	ANÁLISIS AVANZADO
AI is now off in Firefox. Close Firefox completely and open it again.	La IA ya está desactivada en Firefox. Cierre Firefox por completo y vuelva a abrirlo.
AI is still on	La IA sigue activada
AI is turned off	La IA está desactivada
AI model downloaded by {0}: {1}	Modelo de IA descargado por {0}: {1}
AI models are still on this PC	Todavía hay modelos de IA en esta PC
AI settings are back to how they were for: {0}. Close and reopen those browsers. Removed apps come back with their own "Reinstall" button.	Los ajustes de IA volvieron a como estaban para: {0}. Cierre y vuelva a abrir esos navegadores. Las aplicaciones quitadas vuelven con su propio botón "Reinstalar".
AI websites are blocked	Los sitios web de IA están bloqueados
AI websites are still open in	Los sitios web de IA siguen abiertos en
AI websites in	Sitios web de IA en
AI websites: blocked in every browser	Sitios web de IA: bloqueados en todos los navegadores
AI websites: open in {0}	Sitios web de IA: abiertos en {0}
AIFF audio	Audio AIFF
ALAC audio	Audio ALAC
AND MORE!	¡Y MÁS!
APE audio	Audio APE
ASF video	Video ASF
ASKS FIRST	PREGUNTA ANTES
AVI video	Video AVI
About	Acerca de
About my PC	Acerca de mi PC
About the DRDirect Uninstaller	Acerca del DRDirect Uninstaller
About {0} to copy.{1}	Aproximadamente {0} para copiar.{1}
Accept and install	Aceptar e instalar
Activate	Activar
Activated	Activado
Activated until {0}.	Activado hasta {0}.
Activated. Close and reopen the Duplicate Finder.	Activado. Cierre y vuelva a abrir el Duplicate Finder.
Activated. Reopen the Duplicate Finder to use every category.	Activado. Vuelva a abrir el Duplicate Finder para usar todas las categorías.
Activated. Restart the Cleaner to lift the limits.	Activado. Reinicie el Cleaner para quitar los límites.
Activated. Restart the Cleaner to lift the trial limits.	Activado. Reinicie el Cleaner para quitar los límites de la prueba.
Activation code	Código de activación
Activation is not available in this copy.	La activación no está disponible en esta copia.
Active	Activo
Adapter	Adaptador
Add	Agregar
Added: {0}	Agregado: {0}
Adding Windows install or repair to the start-up menu...	Agregando la instalación o reparación de Windows al menú de inicio...
Administrator	Administrador
Administrator permission is required to restart Windows.	Hace falta permiso de administrador para reiniciar Windows.
Adobe Acrobat AI Assistant: {0}	Asistente de IA de Adobe Acrobat: {0}
Adobe Acrobat: turn AI Assistant back on	Adobe Acrobat: volver a activar el Asistente de IA
Adobe Acrobat: turn off AI Assistant	Adobe Acrobat: desactivar el Asistente de IA
Advanced	Avanzado
Advanced removal	Desinstalación avanzada
Advanced removal of the ticked program	Desinstalación avanzada del programa marcado
Advanced removal...	Desinstalación avanzada...
Advanced; Explorer restarts to rebuild it	Avanzado; el Explorador se reinicia para reconstruirla
Advanced; Windows rebuilds this cache	Avanzado; Windows reconstruye esta caché
After the Recycle Bin is emptied, wipes the free space on SSD and NVMe drives so deleted files cannot be brought back, even with recovery programs. Files you still have are not touched. Hard drives are skipped.	Después de vaciar la Papelera de reciclaje, borra el espacio libre de los discos SSD y NVMe para que los archivos eliminados no se puedan recuperar, ni siquiera con programas de recuperación. Los archivos que todavía tiene no se tocan. Los discos duros se omiten.
Age in use: about {0} of running time ({1} hours).	Tiempo de uso: aproximadamente {0} funcionando ({1} horas).
Agree	Estoy de acuerdo
All	Todo
All Activated	Todo activado
All Windows system files are fine. Nothing needed repairing.	Todos los archivos de sistema de Windows están bien. No hacía falta reparar nada.
All checks finished. Nothing was changed. Click View results to choose what to clean.	Terminaron todas las revisiones. No se cambió nada. Haga clic en Ver resultados para elegir qué limpiar.
All good. You can check again any time.	Todo bien. Puede revisar otra vez cuando quiera.
All network components were reset successfully. One last step: please save your work and restart Windows. The new Winsock and TCP/IP settings only become active after a restart.	Todos los componentes de red se restablecieron bien. Un último paso: guarde su trabajo y reinicie Windows. Los nuevos ajustes de Winsock y TCP/IP solo se activan después de reiniciar.
All protection is on. Nothing was changed.	Toda la protección está activada. No se cambió nada.
All users	Todos los usuarios
All {0} drive(s) are in great health	Los {0} disco(s) están en muy buen estado
Allow the DRDirect Uninstaller through Controlled folder access?	¿Permitir el DRDirect Uninstaller en el Acceso controlado a carpetas?
Already installed.	Ya está instalado.
Already off: the Claude website is blocked.	Ya está desactivado: el sitio web de Claude está bloqueado.
Already on - the Cleaner has not turned it off on this PC.	Ya está activado - el Cleaner no lo ha desactivado en esta PC.
Already on - the Cleaner has not turned it off.	Ya está activado - el Cleaner no lo ha desactivado.
Already removed from this PC.	Ya se quitó de esta PC.
Already uninstalled. Use Reinstall to put it back.	Ya está desinstalado. Use Reinstalar para volver a ponerlo.
Already-installed update installers	Instaladores de actualizaciones ya instaladas
Also delete my Duplicate Finder licence	Borrar también mi licencia del Duplicate Finder
Also delete my reports, licence and safe copies	Borrar también mis informes, mi licencia y las copias de seguridad
Also put {0} install or repair on this Rescue USB?	¿Poner también la instalación o reparación de {0} en esta USB de rescate?
Also scan drives	Analizar también los discos
Also: {0} install or repair, from {1}. Copying Windows takes a while.	También: instalación o reparación de {0}, desde {1}. Copiar Windows tarda un rato.
An automatic proxy script is set: {0}	Hay un script de proxy automático configurado: {0}
An error occurred	Ocurrió un error
Analysis complete	Análisis terminado
Analysis unavailable	Análisis no disponible
Analyzing this PC	Analizando esta PC
Another Windows repair ({0}) was still running after {1} minutes, so System File Checker was not started. Restart the PC and run it again.	Otra reparación de Windows ({0}) seguía funcionando después de {1} minutos, así que no se inició el Comprobador de archivos de sistema. Reinicie la PC y vuelva a ejecutarlo.
Another Windows repair ({0}) was still running after {1} minutes, so {2} was not started. Restart the PC and run it again.	Otra reparación de Windows ({0}) seguía funcionando después de {1} minutos, así que no se inició {2}. Reinicie la PC y vuelva a ejecutarlo.
Another free try: one cleanup run and one duplicate category.	Otra prueba gratis: una limpieza y una categoría de duplicados.
Any of the Windows firewall, Microsoft Defender real-time protection and Windows Update that is off will be switched back on.	Lo que esté desactivado del firewall de Windows, la protección en tiempo real de Microsoft Defender y Windows Update se volverá a activar.
Any size	Cualquier tamaño
App and PowerShell logs	Registros de aplicaciones y de PowerShell
App caches	Cachés de aplicaciones
App caches (Discord, Spotify, Slack, Teams, Steam)	Cachés de aplicaciones (Discord, Spotify, Slack, Teams, Steam)
App is installed	La aplicación está instalada
App is removed	La aplicación está quitada
Archives	Archivos comprimidos
Ask DRDirect for a new build.{0}	Pida a DRDirect una versión nueva.{0}
Asking Microsoft what drivers are available for this PC. This can take up to a minute.	Preguntando a Microsoft qué controladores hay para esta PC. Puede tardar hasta un minuto.
Asking Windows nicely to behave...	Pidiéndole a Windows con cariño que se porte bien...
Asks Windows to release idle memory held by running programs, like PC Manager Boost. Nothing is closed and no data is lost; programs reload what they need.	Le pide a Windows que libere la memoria sin usar de los programas abiertos, como PC Manager Boost. No se cierra nada ni se pierden datos; los programas vuelven a cargar lo que necesitan.
At the same rate of use: very little wear so far, so many years left. Too early to give a closer figure.	Al mismo ritmo de uso: muy poco desgaste hasta ahora, así que le quedan muchos años. Es muy pronto para dar una cifra más exacta.
At the same rate of use: {0}. This is only a rough guess.	Al mismo ritmo de uso: {0}. Es solo un cálculo aproximado.
Attention	Atención
Audiobook	Audiolibro
Auto	Automático
Automatic restart failed:	Falló el reinicio automático:
Available	Disponible
Average speed:   {0}/s	Velocidad media:   {0}/s
BACKUP	COPIA DE SEGURIDAD
BACKUP FILE	ARCHIVO DE COPIA DE SEGURIDAD
BIOS version	Versión del BIOS
Back	Atrás
Back to simple view	Volver a la vista sencilla
Back to the Cleaner	Volver al Cleaner
Back to the top of the menu	Volver al principio del menú
Back to top	Volver arriba
Backup file	Archivo de copia de seguridad
Backup file back onto a drive	Archivo de copia de seguridad de vuelta a un disco
Backup file saved:	Archivo de copia de seguridad guardado:
Battery	Batería
Battery health	Salud de la batería
Bitmap image	Imagen de mapa de bits
Block AI websites	Bloquear sitios web de IA
Blocks ChatGPT, Gemini, Copilot, Perplexity, DeepSeek, Grok, Meta AI and 15 more AI websites in Edge, Chrome, Brave and Firefox. Claude is left open. Only browsers that are signed in are changed (Brave has no sign-in). The browsers will show "Managed by your organization" while this is on.	Bloquea ChatGPT, Gemini, Copilot, Perplexity, DeepSeek, Grok, Meta AI y 15 sitios web de IA más en Edge, Chrome, Brave y Firefox. Claude se deja abierto. Solo se cambian los navegadores con la sesión iniciada (Brave no tiene inicio de sesión). Los navegadores mostrarán "Administrado por su organización" mientras esto esté activado.
Blocks the Claude website (claude.ai) in Edge, Chrome, Brave and Firefox. The Claude app stays installed and is never touched. Only browsers that are signed in are changed (Brave has no sign-in). Turn it back on any time.	Bloquea el sitio web de Claude (claude.ai) en Edge, Chrome, Brave y Firefox. La aplicación de Claude se queda instalada y nunca se toca. Solo se cambian los navegadores con la sesión iniciada (Brave no tiene inicio de sesión). Vuelva a activarlo cuando quiera.
Brave: turn Leo AI back on	Brave: volver a activar Leo AI
Brave: turn off Leo AI	Brave: desactivar Leo AI
Brave: uninstall completely	Brave: desinstalar por completo
Broadcast video	Video de transmisión
Broken programs only	Solo programas dañados
Browse	Examinar
Browse for  ▾	Buscar en  ▾
Browse...	Examinar...
Browser Assistant	Asistente del navegador
Browser caches	Cachés de los navegadores
Browser home page, search engine and forced extensions: nothing unusual.	Página de inicio, buscador y extensiones forzadas del navegador: nada raro.
Button error:	Error del botón:
Byte-for-byte	Byte por byte
CAN BE UNDONE	SE PUEDE DESHACER
CHECK IT	REVÍSELO
CHKDSK could not complete the scan of C:. This usually means the volume is unavailable or the disk is failing. Check Event Viewer and the drive health before relying on this result.	CHKDSK no pudo terminar el análisis de C:. Esto suele querer decir que el volumen no está disponible o que el disco está fallando. Revise el Visor de eventos y la salud del disco antes de confiar en este resultado.
CHKDSK disk check (deep drive test)	Revisión de disco CHKDSK (prueba a fondo del disco)
CHKDSK finished but did not report a result. This normally means the check was stopped before it ended. The report above, if present, still shows what it found.	CHKDSK terminó pero no dio ningún resultado. Normalmente esto quiere decir que la revisión se detuvo antes de acabar. El informe de arriba, si está, muestra igual lo que encontró.
CHKDSK finished with an unexpected result code ({0}). The report above, if present, shows what it found.	CHKDSK terminó con un código de resultado inesperado ({0}). El informe de arriba, si está, muestra lo que encontró.
CHKDSK found no file system problems on C:.	CHKDSK no encontró problemas en el sistema de archivos de C:.
CHKDSK found problems on C: and repaired them online. No restart is needed.	CHKDSK encontró problemas en C: y los reparó en línea. No hace falta reiniciar.
CHKDSK found problems on C: that it cannot repair while Windows is running. They have been logged for offline repair. Run "chkdsk C: /spotfix" from an administrator command prompt and restart when prompted.	CHKDSK encontró problemas en C: que no puede reparar mientras Windows está funcionando. Quedaron anotados para repararlos sin conexión. Ejecute "chkdsk C: /spotfix" desde un símbolo del sistema de administrador y reinicie cuando se lo pida.
CHKDSK reported:	CHKDSK informó:
CHOOSE A FOLDER	ELIJA UNA CARPETA
CLEANING THIS PC	LIMPIANDO ESTA PC
COPY FROM	COPIAR DESDE
COPY ONTO	COPIAR EN
CSV data	Datos CSV
CUSTOM SCAN	ANÁLISIS PERSONALIZADO
Cache and logs only; synced files are not touched	Solo caché y registros; los archivos sincronizados no se tocan
Cache only; passwords, cookies, and sessions preserved	Solo caché; se conservan contraseñas, cookies y sesiones
Camcorder video	Video de videocámara
Cancel	Cancelar
Cancel shut down	Cancelar el apagado
Cancellation requested. The current Windows operation will finish safely.	Se pidió cancelar. La operación actual de Windows terminará de forma segura.
Cancelled - your PC stays on.	Cancelado - su PC se queda encendida.
Cannot move on the source drive (error	No se puede mover en el disco de origen (error
Cannot move on the target drive (error	No se puede mover en el disco de destino (error
Cannot read the source drive at	No se puede leer el disco de origen en
Cannot read the used-space map (error	No se puede leer el mapa del espacio usado (error
Cannot tell - check it yourself	No se puede saber - revíselo usted mismo
Cannot write the image file (error	No se puede escribir el archivo de imagen (error
Cannot write the target drive at	No se puede escribir el disco de destino en
Canon RAW photo	Foto RAW de Canon
Capacity	Capacidad
Caution	Precaución
Certificate	Certificado
Certificate check:	Revisión del certificado:
ChatGPT app	Aplicación de ChatGPT
ChatGPT app: uninstall completely	Aplicación de ChatGPT: desinstalar por completo
ChatGPT, Gemini, Copilot and other AI websites are now blocked in {0}, and Claude is left open. Close and reopen the browser. It will show "Managed by your organization" - that is what keeps them blocked. "Turn back on" removes it.	ChatGPT, Gemini, Copilot y otros sitios web de IA ya están bloqueados en {0}, y Claude se deja abierto. Cierre y vuelva a abrir el navegador. Mostrará "Administrado por su organización" - eso es lo que los mantiene bloqueados. "Volver a activar" lo quita.
Check	Revisar
Check Defender exclusions	Revisar las exclusiones de Defender
Check a backup	Revisar una copia de seguridad
Check a backup file	Revisar un archivo de copia de seguridad
Check again	Revisar otra vez
Check all	Marcar todo
Check complete	Revisión terminada
Check for Windows updates and install them now?	¿Buscar actualizaciones de Windows e instalarlas ahora?
Check for driver updates	Buscar actualizaciones de controladores
Check for problems the next time I start my computer	Buscar problemas la próxima vez que inicie mi computadora
Check for updates	Buscar actualizaciones
Check my PC	Revisar mi PC
Check my RAM	Revisar mi RAM
Check my drives	Revisar mis discos
Check my memory	Revisar mi memoria
Check my security and privacy	Revisar mi seguridad y privacidad
Check now	Revisar ahora
Check off	Desmarcar
Check power and heat	Revisar la energía y el calor
Check that the internet is on, then try again.	Compruebe que Internet esté funcionando y vuelva a intentarlo.
Checked today: all good. No need to check again for now.	Revisado hoy: todo bien. Por ahora no hace falta revisar otra vez.
Checked today: something needs attention. Click to check again.	Revisado hoy: algo necesita atención. Haga clic para revisar otra vez.
Checked: something needs attention. Click to check again.	Revisado: algo necesita atención. Haga clic para revisar otra vez.
Checking	Revisando
Checking Windows system files: {0}% done	Revisando los archivos de sistema de Windows: {0} % hecho
Checking Windows system files…	Revisando los archivos de sistema de Windows…
Checking behind the sofa for missing files...	Buscando archivos perdidos detrás del sofá...
Checking for updates...	Buscando actualizaciones...
Checking temporary files and browser caches…	Revisando los archivos temporales y las cachés de los navegadores…
Checking temporary files, browser data, and maintenance settings. Nothing is being changed.	Revisando los archivos temporales, los datos de los navegadores y los ajustes de mantenimiento. No se está cambiando nada.
Checking the download...	Revisando la descarga...
Checking your RAM is a long test. Windows has to restart to run it, so save your work first. Only tick it if you are ready to wait. The Cleaner never restarts the PC by itself.	Revisar su RAM es una prueba larga. Windows tiene que reiniciarse para hacerla, así que guarde su trabajo primero. Márquela solo si está listo para esperar. El Cleaner nunca reinicia la PC por su cuenta.
Checking…	Revisando…
Checks for Windows 10/11 updates and installs them, in its own window. A restart may be needed afterwards.	Busca actualizaciones de Windows 10/11 y las instala, en su propia ventana. Puede hacer falta reiniciar después.
Checks that the firewall, virus protection and Windows Update are all switched on. It only looks - nothing is changed.	Revisa que el firewall, la protección antivirus y Windows Update estén todos activados. Solo mira - no se cambia nada.
Checks the C: file system for corruption while Windows keeps running. Reports what it finds, repairs what is safe to repair, and never schedules a restart.	Revisa si el sistema de archivos de C: está dañado mientras Windows sigue funcionando. Informa lo que encuentra, repara lo que es seguro reparar, y nunca programa un reinicio.
Checks your drives (SSD and NVMe too), memory, processor, heat, security, spyware, startup apps and large files in one go. Nothing is changed.	Revisa de una vez sus discos (también SSD y NVMe), la memoria, el procesador, el calor, la seguridad, los programas espía, las aplicaciones de inicio y los archivos grandes. No se cambia nada.
Checksum	Suma de comprobación
Chipset, LAN, Wi-Fi, audio and BIOS drivers come from the maker, not Windows Update. This opens their page in your browser. Nothing is downloaded or installed.	Los controladores del chipset, la red LAN, el Wi-Fi, el audio y el BIOS vienen del fabricante, no de Windows Update. Esto abre su página en el navegador. No se descarga ni se instala nada.
Choose No to do it later. Nothing changes unless you choose Yes.	Elija No para hacerlo más tarde. No cambia nada a menos que elija Sí.
Choose No to restart later yourself. Nothing restarts unless you choose Yes.	Elija No para reiniciar usted mismo más tarde. No se reinicia nada a menos que elija Sí.
Choose a drive to copy from and a drive to copy onto.	Elija un disco de donde copiar y un disco donde copiar.
Choose a folder	Elija una carpeta
Choose a folder, or tick a cloud service or a drive to scan.	Elija una carpeta, o marque un servicio en la nube o un disco para analizar.
Choose a level, or select individual tasks below.	Elija un nivel, o seleccione tareas sueltas abajo.
Choose cleanup level	Elija el nivel de limpieza
Choose one of the program's files	Elija uno de los archivos del programa
Choose programs	Elegir programas
Choose the drive to restore onto.	Elija el disco donde restaurar.
Choose the drive to secure.	Elija el disco que quiere proteger.
Choose the folder of the program you want to remove	Elija la carpeta del programa que quiere quitar
Choose the image file to restore.	Elija el archivo de imagen que quiere restaurar.
Choose the installer of the program you want to install	Elija el instalador del programa que quiere instalar
Choose the program's folder	Elija la carpeta del programa
Choose the record of the program you want to remove completely	Elija el registro del programa que quiere quitar por completo
Choose the {0} ISO file	Elija el archivo ISO de {0}
Choose two different drives.	Elija dos discos distintos.
Choose where to save the image.	Elija dónde guardar la imagen.
Chrome: turn Gemini and AI Mode back on	Chrome: volver a activar Gemini y el Modo IA
Chrome: turn off Gemini and AI Mode	Chrome: desactivar Gemini y el Modo IA
Chrome: uninstall completely	Chrome: desinstalar por completo
Claude app	Aplicación de Claude
Claude app: uninstall completely	Aplicación de Claude: desinstalar por completo
Claude is OFF - claude.ai blocked in your browsers	Claude está DESACTIVADO - claude.ai bloqueado en sus navegadores
Claude is OFF - website blocked	Claude está DESACTIVADO - sitio web bloqueado
Claude is ON - claude.ai is open in your browsers	Claude está ACTIVADO - claude.ai está abierto en sus navegadores
Claude is ON - website open	Claude está ACTIVADO - sitio web abierto
Claude is left alone. Bookmarks, passwords and chats stay in their accounts.	Claude se deja como está. Los marcadores, las contraseñas y los chats se quedan en sus cuentas.
Claude website: turn back on	Sitio web de Claude: volver a activar
Claude website: turn off	Sitio web de Claude: desactivar
Clean	Limpiar
Clean my PC	Limpiar mi PC
Cleaning history	Historial de limpiezas
Cleaning time - press here	Hora de limpiar - presione aquí
Cleanup	Limpieza
Clear ARP cache	Vaciar la caché ARP
Clear WinHTTP proxy	Quitar el proxy de WinHTTP
Clear all filters	Quitar todos los filtros
Clear all history	Borrar todo el historial
Clear it now?	¿Borrarlo ahora?
Clear my ticks	Quitar mis marcas
Cleared browser cache {0} of {1}.	Se vació la caché del navegador {0} de {1}.
Cleared {0} developer cache folder(s).	Se vaciaron {0} carpeta(s) de caché de desarrollo.
Cleared {0} game launcher cache folder(s).	Se vaciaron {0} carpeta(s) de caché de lanzadores de juegos.
Cleared {0} graphics shader cache folder(s).	Se vaciaron {0} carpeta(s) de caché de sombreadores gráficos.
Cleared {0} {1} cache location(s). Synced files were not touched.	Se vaciaron {0} ubicación(es) de caché de {1}. Los archivos sincronizados no se tocaron.
Clears already-installed update installers cached under SoftwareDistribution\Download. Windows re-downloads only what it needs next time.	Borra los instaladores de actualizaciones ya instaladas guardados en SoftwareDistribution\Download. Windows vuelve a descargar solo lo que necesite la próxima vez.
Clears cache files while preserving passwords, bookmarks, cookies, and active sessions.	Borra los archivos de caché y conserva contraseñas, marcadores, cookies y sesiones abiertas.
Clears cached thumbnail images. Windows rebuilds them the next time you browse those files.	Borra las miniaturas guardadas. Windows las vuelve a crear la próxima vez que vea esos archivos.
Clears saved graphics files from DirectX and the NVIDIA, AMD and Intel drivers. Games rebuild them by themselves, so the first launch afterwards can be choppy for a few seconds.	Borra los archivos gráficos guardados de DirectX y de los controladores de NVIDIA, AMD e Intel. Los juegos los vuelven a crear solos, así que el primer arranque después puede ir a saltos unos segundos.
Clears taskbar jump lists and the Recent Items list. Files you pinned inside an app's jump list are removed too. Taskbar icons and Quick Access folders are kept.	Borra las listas de accesos directos de la barra de tareas y la lista de Elementos recientes. También se quitan los archivos que ancló dentro de la lista de una aplicación. Los iconos de la barra de tareas y las carpetas de Acceso rápido se conservan.
Clears the Application and System event logs. Removes diagnostic history used for troubleshooting. The Security log is never touched.	Borra los registros de eventos de Aplicación y Sistema. Quita el historial de diagnóstico que se usa para resolver problemas. El registro de Seguridad nunca se toca.
Clears the Microsoft Store and PowerShell logs, including the record of PowerShell commands that were run. Disk and driver logs are left alone so they can still help with troubleshooting.	Borra los registros de Microsoft Store y PowerShell, incluido el registro de los comandos de PowerShell que se ejecutaron. Los registros de discos y controladores se dejan, para que sigan ayudando a resolver problemas.
Clears the Microsoft Store cache. This fixes a Store that will not open or update. Your apps and purchases are not touched.	Borra la caché de Microsoft Store. Esto arregla una Tienda que no abre o no se actualiza. Sus aplicaciones y compras no se tocan.
Clears the Prefetch cache. Windows rebuilds it and app launches may initially be slower.	Borra la caché Prefetch. Windows la vuelve a crear y al principio las aplicaciones pueden abrir más lento.
Clears the download caches of npm, pip, NuGet, Yarn and Go. Your projects and installed packages are not touched. The next install or build downloads again, so it is slower once.	Borra las cachés de descarga de npm, pip, NuGet, Yarn y Go. Sus proyectos y paquetes instalados no se tocan. La próxima instalación o compilación vuelve a descargar, así que esa vez va más lenta.
Clears the icon cache and restarts Explorer to rebuild it. Fixes blank or wrong icons. The taskbar and desktop will flash off and back on and open folder windows will close. Do not run it while File Explorer is copying or moving files.	Borra la caché de iconos y reinicia el Explorador para volver a crearla. Arregla iconos en blanco o equivocados. La barra de tareas y el escritorio se apagarán y volverán a aparecer, y se cerrarán las ventanas de carpetas abiertas. No lo ejecute mientras el Explorador de archivos esté copiando o moviendo archivos.
Clears the list Windows keeps of program names it has shown you. Windows rebuilds it by itself, and no program is removed.	Borra la lista que Windows guarda de los nombres de programas que le ha mostrado. Windows la vuelve a crear solo, y no se quita ningún programa.
Clears the list of documents you opened recently. The documents themselves are kept.	Borra la lista de documentos que abrió hace poco. Los documentos se conservan.
Clears the local cache and logs Dropbox leaves on this PC. Your synced files are not touched.	Borra la caché local y los registros que Dropbox deja en esta PC. Sus archivos sincronizados no se tocan.
Clears the local cache and logs Google Drive leaves on this PC. Your synced files are not touched.	Borra la caché local y los registros que Google Drive deja en esta PC. Sus archivos sincronizados no se tocan.
Clears the local cache and logs MEGA leaves on this PC. Your synced files are not touched.	Borra la caché local y los registros que MEGA deja en esta PC. Sus archivos sincronizados no se tocan.
Clears the local cache and logs OneDrive leaves on this PC. Your synced files are not touched.	Borra la caché local y los registros que OneDrive deja en esta PC. Sus archivos sincronizados no se tocan.
Clears the local cache and logs iCloud leaves on this PC. Your synced files are not touched.	Borra la caché local y los registros que iCloud deja en esta PC. Sus archivos sincronizados no se tocan.
Clears the log of what Microsoft Defender found and scanned in the past. Defender stays on and keeps protecting this PC; only the history is removed.	Borra el registro de lo que Microsoft Defender encontró y analizó en el pasado. Defender sigue activado y sigue protegiendo esta PC; solo se quita el historial.
Clears the peer-to-peer Windows Update cache. Windows rebuilds it as needed.	Borra la caché de Windows Update entre equipos. Windows la vuelve a crear cuando hace falta.
Clears the temporary cache these apps keep on this PC. They rebuild it by themselves, so the first start afterwards can be a little slower. Logins, chats and downloaded music are not touched.	Borra la caché temporal que estas aplicaciones guardan en esta PC. La vuelven a crear solas, así que el primer arranque después puede ser un poco más lento. Los inicios de sesión, los chats y la música descargada no se tocan.
Clears the web page caches kept by Steam and the Epic Games launcher. Games, saves and logins are not touched. The launchers rebuild these by themselves, so their store pages may load slowly once.	Borra las cachés de páginas web de Steam y del lanzador de Epic Games. Los juegos, las partidas guardadas y los inicios de sesión no se tocan. Los lanzadores las vuelven a crear solos, así que sus páginas de tienda pueden cargar lento una vez.
Clears what you have typed into File Explorer's search box. Your files are untouched.	Borra lo que ha escrito en el cuadro de búsqueda del Explorador de archivos. Sus archivos no se tocan.
Click here to see it working	Haga clic aquí para verlo funcionar
Click to go to the progress page	Haga clic para ir a la página de avance
Click to read a short, friendly note	Haga clic para leer una nota corta y amigable
Click to see how long each scan takes on this PC	Haga clic para ver cuánto tarda cada análisis en esta PC
Clipboard	Portapapeles
Clone & Backup	Clonar y respaldar
Clone & Backup could not open that screen:	Clonar y respaldar no pudo abrir esa pantalla:
Clone & Backup is not included in this copy of the Cleaner.	Clonar y respaldar no está incluido en esta copia del Cleaner.
Close	Cerrar
Close Chrome and Edge before running, so the AI model they downloaded can be deleted.	Cierre Chrome y Edge antes de ejecutarlo, para que se pueda borrar el modelo de IA que descargaron.
Close and reopen the program to start using it. No PC restart is needed.	Cierre y vuelva a abrir el programa para empezar a usarlo. No hace falta reiniciar la PC.
Close first:	Cierre primero:
Close them now? (Yes = close them, No = remove anyway, Cancel = stop)	¿Cerrarlos ahora? (Sí = cerrarlos, No = quitar de todos modos, Cancelar = detener)
Close this icon	Cerrar este icono
Close your browsers first. Saved passwords and bookmarks are kept. This cannot be undone. DRDirect is not responsible for any sign-in or password you cannot get back.	Cierre primero sus navegadores. Se conservan las contraseñas guardadas y los marcadores. Esto no se puede deshacer. DRDirect no es responsable de ningún inicio de sesión ni contraseña que usted no pueda recuperar.
Close {0} first, then you can close the Cleaner.	Cierre {0} primero, y después podrá cerrar el Cleaner.
Code	Código
Color legend	Leyenda de colores
Columns	Columnas
Compact browser databases	Compactar las bases de datos de los navegadores
Compacted {0} database(s), {1} MB smaller.	Se compactaron {0} base(s) de datos, {1} MB más pequeñas.
Comparing {0} possible matches...	Comparando {0} posibles coincidencias...
Completed	Terminado
Completely removes a program you installed with tracking. Everything is backed up first.	Quita por completo un programa que usted instaló con seguimiento. Primero se hace copia de todo.
Compressing	Comprimiendo
Compressing and locking	Comprimiendo y bloqueando
Confidence	Confianza
Confidence rating	Nivel de confianza
Confirm	Confirmar
Confirm removal	Confirmar la desinstalación
Confirm restart	Confirmar el reinicio
Confirm shut down	Confirmar el apagado
Contact DRDirect for a copy for this machine.	Pida a DRDirect una copia para esta máquina.
Contact DRDirect for a key to unlock the {0} on this machine.	Pida a DRDirect una clave para desbloquear {0} en esta máquina.
Contact DRDirect to be sent an activation code for this machine.	Pida a DRDirect que le envíe un código de activación para esta máquina.
Contact DRDirect to buy it. They will send you the program and a code for this machine.	Contacte a DRDirect para comprarlo. Le enviarán el programa y un código para esta máquina.
Contact DRDirect to continue using the {0} on this machine.	Contacte a DRDirect para seguir usando {0} en esta máquina.
Continue	Continuar
Continue?	¿Continuar?
Controlled folder access	Acceso controlado a carpetas
Cookie cleanup can end active website and webmail sessions.	Borrar las cookies puede cerrar las sesiones abiertas de sitios web y del correo web.
Cookies and website traces	Cookies y rastros de sitios web
Copied whole, because they cannot be mapped:	Copiado entero, porque no se puede mapear:
Copies marked to remove	Copias marcadas para quitar
Copilot app	Aplicación de Copilot
Copilot app: uninstall completely	Aplicación de Copilot: desinstalar por completo
Copilot is now off in Edge. Close Edge completely and open it again.	Copilot ya está desactivado en Edge. Cierre Edge por completo y vuelva a abrirlo.
Copying	Copiando
Copying Windows Setup failed (robocopy code {0}).	Falló la copia del Programa de instalación de Windows (código de robocopy {0}).
Copying failed (robocopy code {0}). From: {1}  To: {2}	Falló la copia (código de robocopy {0}). Desde: {1}  Hacia: {2}
Copying onto a smaller drive works only for drives with a GPT partition table (all Windows 11 PCs). This drive uses MBR.	Copiar a un disco más pequeño solo funciona con discos que tienen una tabla de particiones GPT (todas las PC con Windows 11). Este disco usa MBR.
Copying the rescue system...	Copiando el sistema de rescate...
Copying {0} (this takes a while)...	Copiando {0} (esto tarda un rato)...
Copying {0} Setup...	Copiando el programa de instalación de {0}...
Copying {0} in parts (this takes a while)...	Copiando {0} por partes (esto tarda un rato)...
Copyright (c) 2026 DRDirect. All rights reserved.	Copyright (c) 2026 DRDirect. Todos los derechos reservados.
Could not add Windows to the {0} start-up menu.	No se pudo agregar Windows al menú de inicio de {0}.
Could not change Notepad's setting (code {0}).	No se pudo cambiar el ajuste del Bloc de notas (código {0}).
Could not check	No se pudo revisar
Could not check for updates: {0}	No se pudo buscar actualizaciones: {0}
Could not clear the Defender history log: {0}	No se pudo borrar el registro del historial de Defender: {0}
Could not clear {0}: {1}	No se pudo vaciar {0}: {1}
Could not clear:	No se pudo vaciar:
Could not delete	No se pudo borrar
Could not delete the report.	No se pudo borrar el informe.
Could not download the Setup Wizard:	No se pudo descargar el Asistente de instalación:
Could not empty the clipboard: {0}	No se pudo vaciar el portapapeles: {0}
Could not find the DRDirect Duplicate Finder beside the application.	No se encontró el DRDirect Duplicate Finder junto a la aplicación.
Could not fully remove {0}: {1}	No se pudo quitar por completo {0}: {1}
Could not get the update:	No se pudo obtener la actualización:
Could not install winget:	No se pudo instalar winget:
Could not list the SSD drives: {0}	No se pudo listar los discos SSD: {0}
Could not open Notepad's settings (code {0}).	No se pudo abrir los ajustes del Bloc de notas (código {0}).
Could not open Notepad's settings (code {0}). Close Notepad and try again.	No se pudo abrir los ajustes del Bloc de notas (código {0}). Cierre el Bloc de notas e inténtelo otra vez.
Could not open Windows Security: {0}	No se pudo abrir Seguridad de Windows: {0}
Could not open that file:	No se pudo abrir ese archivo:
Could not open the DRDirect Uninstaller Program: {0}	No se pudo abrir el programa DRDirect Uninstaller: {0}
Could not open the Microsoft Store: {0}	No se pudo abrir Microsoft Store: {0}
Could not open the drive for direct copying.	No se pudo abrir el disco para la copia directa.
Could not reach the update server. You are still running the version you have.	No se pudo llegar al servidor de actualizaciones. Sigue usando la versión que tiene.
Could not read	No se pudo leer
Could not read the Store apps:	No se pudo leer las aplicaciones de la Tienda:
Could not read the programs:	No se pudo leer los programas:
Could not read which parts of partition {0} hold data, so nothing was copied. ({1})	No se pudo leer qué partes de la partición {0} tienen datos, así que no se copió nada. ({1})
Could not read which parts of partition {0} hold data, so nothing was copied. Open the Imager as administrator and try again. ({1})	No se pudo leer qué partes de la partición {0} tienen datos, así que no se copió nada. Abra el Imager como administrador e inténtelo otra vez. ({1})
Could not read which parts of the drive hold data, so nothing was copied. ({0})	No se pudo leer qué partes del disco tienen datos, así que no se copió nada. ({0})
Could not read {0}: {1}	No se pudo leer {0}: {1}
Could not remove	No se pudo quitar
Could not remove restore point '{0}' (code {1}).	No se pudo quitar el punto de restauración '{0}' (código {1}).
Could not remove: {0}	No se pudo quitar: {0}
Could not shred the free space on {0}: {1}	No se pudo triturar el espacio libre en {0}: {1}
Could not start its uninstaller:	No se pudo iniciar su desinstalador:
Could not start the Duplicate Finder: {0}	No se pudo iniciar el Duplicate Finder: {0}
Could not start the installer:	No se pudo iniciar el instalador:
Could not start the update window: {0}	No se pudo iniciar la ventana de actualización: {0}
Could not start the winget install: {0}	No se pudo iniciar la instalación de winget: {0}
Could not start winget: {0}	No se pudo iniciar winget: {0}
Could not switch to the Cleaner: {0}	No se pudo pasar al Cleaner: {0}
Crazy Nutty 3D	3D Loco Chiflado
Create a Rescue USB	Crear una USB de rescate
Create or replace a Rescue USB	Crear o reemplazar una USB de rescate
Create restore point	Crear un punto de restauración
Creates a Windows restore point before repair operations when System Protection is available.	Crea un punto de restauración de Windows antes de las reparaciones cuando la Protección del sistema está disponible.
Current user	Usuario actual
Custom	Personalizado
Custom (items picked by hand)	Personalizado (elementos elegidos a mano)
Custom selection. Security and drive-health operations remain manual.	Selección personalizada. Las operaciones de seguridad y de salud de los discos siguen siendo manuales.
Customize Copilot key on keyboard	Personalizar la tecla Copilot del teclado
DISM RestoreHealth	DISM RestoreHealth
DISM component cleanup	Limpieza de componentes DISM
DNG RAW photo	Foto RAW DNG
DRDirect App Updater	DRDirect App Updater
DRDirect Clone & Backup	DRDirect Clonar y respaldar
DRDirect Imager - timing of this image	DRDirect Imager - tiempos de esta imagen
DRDirect PC Cleaner	DRDirect PC Cleaner
DRDirect PC Cleaner - Before Maintenance	DRDirect PC Cleaner - Antes del mantenimiento
DRDirect PC Cleaner - Clone & Backup	DRDirect PC Cleaner - Clonar y respaldar
DRDirect PC Cleaner - Maintenance Report	DRDirect PC Cleaner - Informe de mantenimiento
DRDirect PC Cleaner - Scan refused	DRDirect PC Cleaner - Análisis rechazado
DRDirect PC Cleaner - Windows install USB	DRDirect PC Cleaner - USB de instalación de Windows
DRDirect PC Cleaner - safety point before changes	DRDirect PC Cleaner - punto de seguridad antes de los cambios
DRDirect PC Cleaner maintenance completed. Restarting to finish Windows maintenance.	El mantenimiento de DRDirect PC Cleaner terminó. Reiniciando para terminar el mantenimiento de Windows.
DRDirect PC Cleaner maintenance completed. Shutting down as you asked.	El mantenimiento de DRDirect PC Cleaner terminó. Apagando como usted pidió.
DRDirect PC Cleaner update icon	Icono de actualización de DRDirect PC Cleaner
DRDirect PC Cleaner will now close and open again by itself.	DRDirect PC Cleaner se va a cerrar y abrir otra vez solo.
DRDirect PC Cleaner: update ready ({0})	DRDirect PC Cleaner: actualización lista ({0})
DRDirect Pro Tech Uninstaller	DRDirect Pro Tech Uninstaller
DRDirect Pro Tech\nUninstaller	DRDirect Pro Tech\nUninstaller
DRDirect Rescue USB - Warning	DRDirect Rescue USB - Advertencia
DRDirect Rescue system	Sistema de rescate DRDirect
DRDirect Uninstaller	DRDirect Uninstaller
DRDirect Uninstaller Program	Programa DRDirect Uninstaller
DRDirect Uninstaller is removing {0}	DRDirect Uninstaller está quitando {0}
DRDirect backup file (*.drimg)|*.drimg	Archivo de copia de seguridad DRDirect (*.drimg)|*.drimg
DRDirect image (*.drimg)|*.drimg	Imagen DRDirect (*.drimg)|*.drimg
DUPLICATE SETS	GRUPOS DE DUPLICADOS
DVD video	Video DVD
Danger	Peligro
Dashboard	Panel principal
Data read:       {0} (empty space is skipped)	Datos leídos:       {0} (el espacio vacío se omite)
Deep scan: looks for all of the program's leftover files, folders, services and settings in the registry and on the hard drive. System folders and drives are never touched. The extra accounts option also checks the other accounts' AppData folders (files and folders only).	Análisis a fondo: busca todos los archivos, carpetas, servicios y ajustes que el programa dejó en el registro y en el disco duro. Las carpetas del sistema y los discos nunca se tocan. La opción de otras cuentas también revisa las carpetas AppData de las otras cuentas (solo archivos y carpetas).
Deeper	Más a fondo
Defender exclusions on this PC ({0}):	Exclusiones de Defender en esta PC ({0}):
Defender exclusions: CHECK THESE	Exclusiones de Defender: REVÍSELAS
Defender exclusions: NO PROBLEMS FOUND	Exclusiones de Defender: NO SE ENCONTRARON PROBLEMAS
Defender full scan	Análisis completo de Defender
Defender history cleared. Defender is still on and protecting this PC.	Se borró el historial de Defender. Defender sigue activado y protegiendo esta PC.
Defender quick scan	Análisis rápido de Defender
Delete	Borrar
Delete downloaded AI models	Borrar los modelos de IA descargados
Delete selected	Borrar lo seleccionado
Delete this report?	¿Borrar este informe?
Deleted files and cleared caches cannot be brought back.	Los archivos borrados y las cachés vaciadas no se pueden recuperar.
Deletes older System Restore snapshots, keeping only the most recent one. Reduces how far back you can roll back Windows.	Borra las instantáneas más antiguas de Restaurar sistema y conserva solo la más reciente. Reduce cuánto tiempo atrás puede volver Windows.
Deletes the AI model Chrome and Edge download in the background - often 2 to 4 GB. Close the browser first, and also pick "Turn off" on the Chrome or Edge row, or the browser downloads it again. Only browsers that are signed in are changed.	Borra el modelo de IA que Chrome y Edge descargan en segundo plano - a menudo de 2 a 4 GB. Cierre primero el navegador, y elija también "Desactivar" en la fila de Chrome o Edge, o el navegador lo vuelve a descargar. Solo se cambian los navegadores con la sesión iniciada.
Delivery Optimization cache	Caché de Optimización de distribución
Delivery Optimization cache cmdlet is not available on this system.	El comando de la caché de Optimización de distribución no está disponible en este sistema.
Desktop	Escritorio
Destructive actions always require final confirmation.	Las acciones que borran siempre piden una confirmación final.
Details	Detalles
Developer caches	Cachés de desarrollo
Directional Aid for Users	Ayuda de orientación para los usuarios
Disable TCP heuristics	Desactivar la heurística de TCP
Disabled	Deshabilitado
Disc image	Imagen de disco
Disk {0}	Disco {0}
Disk {0} is not a USB flash drive. Nothing was changed.	El disco {0} no es una memoria USB. No se cambió nada.
Display adapter	Adaptador de pantalla
DivX video	Video DivX
Do you want to be able to put this backup back onto a SMALLER drive (for example a 500 GB)?	¿Quiere poder volver a poner esta copia de seguridad en un disco MÁS PEQUEÑO (por ejemplo, de 500 GB)?
Do you want to continue?	¿Quiere continuar?
Dock: {0} (the dock only passes the drive through; the drive inside is a separate disk)	Base: {0} (la base solo da paso al disco; el disco de dentro es un disco aparte)
Docked drive	Disco en base
Documents	Documentos
Don't worry - this is often very easy to fix. A restart often sorts it.	No se preocupe - esto muchas veces es muy fácil de arreglar. Reiniciar muchas veces lo resuelve.
Done	Listo
Done! The installer added {0} files and {1} settings.	¡Listo! El instalador agregó {0} archivos y {1} ajustes.
Done. No restart is needed.	Listo. No hace falta reiniciar.
Done. Notepad will now open with an empty page.	Listo. El Bloc de notas ahora se abrirá con una página vacía.
Done. Nothing was left behind.	Listo. No quedó nada.
Done. Put back {0} items.	Listo. Se volvieron a poner {0} elementos.
Done. Restart the PC, then open Reliability Monitor again. The chart can take up to 24 hours to redraw.	Listo. Reinicie la PC y vuelva a abrir el Monitor de confiabilidad. La gráfica puede tardar hasta 24 horas en volver a dibujarse.
Done. The apps were removed.	Listo. Se quitaron las aplicaciones.
Download and install it now?	¿Descargarlo e instalarlo ahora?
Download caches; tools fetch again when needed	Cachés de descarga; las herramientas vuelven a descargar cuando hace falta
Download now	Descargar ahora
Downloading the Rescue system...	Descargando el sistema de rescate...
Downloading the Rescue system... {0}%  ({1} of {2} MB)	Descargando el sistema de rescate... {0} %  ({1} de {2} MB)
Downloading the Windows 11 Setup Wizard from Microsoft...	Descargando el Asistente de instalación de Windows 11 desde Microsoft...
Downloading the new version. On a slow connection this can take a minute or two.	Descargando la nueva versión. Con una conexión lenta puede tardar uno o dos minutos.
Downloading winget from Microsoft...	Descargando winget desde Microsoft...
Downloads	Descargas
Downloads the latest available Microsoft Defender security intelligence.	Descarga la inteligencia de seguridad más reciente de Microsoft Defender.
Drive	Disco
Drive health check	Revisión de la salud de los discos
Drive health checks are read-only and do not schedule repairs or restarts.	Las revisiones de salud de los discos solo leen y no programan reparaciones ni reinicios.
Drive into a backup file	Disco a un archivo de copia de seguridad
Drive onto drive	Disco a disco
Drive {0}: is not on disk {1} any more. Nothing was changed.	La unidad {0}: ya no está en el disco {1}. No se cambió nada.
Driver	Controlador
Driver updates	Actualizaciones de controladores
Dropbox cache	Caché de Dropbox
Duplicate Finder opened in its own window, running as your normal user rather than as administrator.	El Duplicate Finder se abrió en su propia ventana, como su usuario normal y no como administrador.
Duplicate Finder opened in its own window.	El Duplicate Finder se abrió en su propia ventana.
Duplicates	Duplicados
Duplicates moved to the Recycle Bin.	Los duplicados se movieron a la Papelera de reciclaje.
EVERYTHING on the USB stick you pick will be erased.	Se borrará TODO lo que haya en la memoria USB que elija.
EXACT DUPLICATE	DUPLICADO EXACTO
Easy	Fácil
Edge is not signed in, so nothing was opened. Sign in to Edge first, then run this again.	Edge no tiene la sesión iniciada, así que no se abrió nada. Inicie sesión en Edge primero y vuelva a ejecutar esto.
Edge is opening. Click the three dots at the top right, open Settings, search for "Copilot" and switch the Copilot button off.	Edge se está abriendo. Haga clic en los tres puntos de arriba a la derecha, abra Configuración, busque "Copilot" y desactive el botón de Copilot.
Edge is opening. Click the three dots at the top right, open Settings, search for "Copilot" and switch the Copilot button on.	Edge se está abriendo. Haga clic en los tres puntos de arriba a la derecha, abra Configuración, busque "Copilot" y active el botón de Copilot.
Edge is opening. Click the three dots at the top right, open Settings, search for "search engine" and pick Google under "Search engine used in the address bar".	Edge se está abriendo. Haga clic en los tres puntos de arriba a la derecha, abra Configuración, busque "motor de búsqueda" y elija Google en "Motor de búsqueda que se usa en la barra de direcciones".
Edge is opening. Click the three dots at the top right, open Settings, search for "search engine" and pick Microsoft Bing under "Search engine used in the address bar".	Edge se está abriendo. Haga clic en los tres puntos de arriba a la derecha, abra Configuración, busque "motor de búsqueda" y elija Microsoft Bing en "Motor de búsqueda que se usa en la barra de direcciones".
Edge was not found on this PC. Nothing was opened.	No se encontró Edge en esta PC. No se abrió nada.
Edge: hide the Copilot button	Edge: ocultar el botón de Copilot
Edge: show the Copilot button again	Edge: volver a mostrar el botón de Copilot
Edge: turn Copilot back on	Edge: volver a activar Copilot
Edge: turn off Copilot	Edge: desactivar Copilot
Edge: uninstall completely	Edge: desinstalar por completo
Edge: use Bing again	Edge: volver a usar Bing
Edge: use Google instead of Bing	Edge: usar Google en vez de Bing
Empties the drop-down list in the Windows Run box (Win+R). Your programs are untouched.	Vacía la lista desplegable del cuadro Ejecutar de Windows (Win+R). Sus programas no se tocan.
Empties whatever you last copied. Nothing else is touched; copy again and it works as before.	Vacía lo último que copió. No se toca nada más; copie otra vez y funciona como antes.
Enable network-file scanning	Activar el análisis de archivos de red
Enabled	Habilitado
Enables Microsoft Defender scanning of files accessed over the network.	Hace que Microsoft Defender analice los archivos que se abren por la red.
Enter the code DRDirect sent you.	Escriba el código que le envió DRDirect.
Enter the code first.	Escriba primero el código.
Enter the owner password:	Escriba la contraseña del propietario:
Entry	Entrada
Erased website trace {0} of {1}.	Se borró el rastro de sitio web {0} de {1}.
Erased {0} website trace item(s){1}. Saved passwords and bookmarks were kept.	Se borraron {0} rastro(s) de sitios web{1}. Se conservaron las contraseñas guardadas y los marcadores.
Erases history, cookies and site data in every browser; passwords and bookmarks stay; signs you out	Borra el historial, las cookies y los datos de sitios en todos los navegadores; se quedan las contraseñas y los marcadores; cierra sus sesiones
Erasing the USB flash drive...	Borrando la memoria USB...
Error	Error
Even deeper 3D: bigger shadows and thicker raised edges. Turns the 3D look on too.	3D todavía más profundo: sombras más grandes y bordes en relieve más gruesos. También activa el aspecto 3D.
Every part of the image is read and tested.	Se lee y se prueba cada parte de la imagen.
Everything	Todo
Everything DRDirect has been removed from this PC. The program will close now.	Todo lo de DRDirect se quitó de esta PC. El programa se va a cerrar ahora.
Everything in the Recycle Bin on your fixed drives	Todo lo que hay en la Papelera de reciclaje de sus discos fijos
Everything known about the highlighted program	Todo lo que se sabe del programa resaltado
Everything looks good. Nothing was changed on this PC.	Todo se ve bien. No se cambió nada en esta PC.
Everything on that stick will be erased.	Se borrará todo lo que hay en esa memoria.
Everything on the USB is erased. It starts this PC only.	Se borra todo lo de la USB. Solo arranca esta PC.
Everything the Cleaner can switch on is already on. Nothing was changed.	Todo lo que el Cleaner puede activar ya está activado. No se cambió nada.
Excel spreadsheet	Hoja de cálculo de Excel
Exit	Salir
Expert	Experto
Expired	Vencido
Export	Exportar
Export the list	Exportar la lista
Export the list...	Exportar la lista...
Extended	Extendido
FILES TICKED	ARCHIVOS MARCADOS
FIX & PROTECT	ARREGLAR Y PROTEGER
FIXING WINDOWS	ARREGLANDO WINDOWS
FLAC audio	Audio FLAC
FREE SPACE	ESPACIO LIBRE
FREE TRY	PRUEBA GRATIS
FREES SPACE	LIBERA ESPACIO
Fail-safe with network	A prueba de fallos con red
Failed	Falló
Fallback report error:	Error del informe de respaldo:
Feeding the hamsters that run Windows...	Dándoles comida a los hámsters que mueven Windows...
File Explorer search history	Historial de búsqueda del Explorador de archivos
File type	Tipo de archivo
Files and passwords stay safe unless you tick them.	Los archivos y las contraseñas quedan a salvo a menos que los marque.
Filtering	Filtrando
Find duplicate files	Buscar archivos duplicados
Find duplicate files, speed and space, security, drive and memory checks, Hibernate, app updates and more.	Buscar archivos duplicados, velocidad y espacio, seguridad, revisión de discos y memoria, Hibernación, actualizaciones de aplicaciones y más.
Find large files	Buscar archivos grandes
Finds files that are 100% identical - same size, same SHA-256, then verified byte-for-byte - and keeps one copy of each set.	Encuentra los archivos que son 100 % idénticos - mismo tamaño, mismo SHA-256, y después comprobados byte por byte - y conserva una copia de cada grupo.
Finished. Click to see it	Terminado. Haga clic para verlo
Finished. Removed {0} items.	Terminado. Se quitaron {0} elementos.
Firefox: turn AI back on	Firefox: volver a activar la IA
Firefox: turn off AI	Firefox: desactivar la IA
Firefox: uninstall completely	Firefox: desinstalar por completo
Firewall	Firewall
Firewall: OFF for {0} networks.	Firewall: DESACTIVADO para las redes {0}.
Firewall: Windows did not report whether its firewall is on.	Firewall: Windows no informó si su firewall está activado.
Firewall: on for all networks.	Firewall: activado para todas las redes.
Firewall: {0} is protecting this PC.	Firewall: {0} está protegiendo esta PC.
First the Rescue system is made on this PC. Microsoft's Windows ADK and Windows PE add-on are downloaded from Microsoft (a big download - keep the internet on). Microsoft's own installers open: follow them and accept Microsoft's licence terms there. This happens only once on this PC.	Primero se hace el sistema de rescate en esta PC. El Windows ADK y el complemento Windows PE de Microsoft se descargan desde Microsoft (una descarga grande - mantenga Internet conectado). Se abren los instaladores de Microsoft: sígalos y acepte allí los términos de licencia de Microsoft. Esto pasa una sola vez en esta PC.
Fix Windows	Arreglar Windows
Fix Windows problems	Arreglar problemas de Windows
Fixed	Arreglado
Flash video	Video Flash
Flush DNS resolver cache	Vaciar la caché de resolución DNS
Folder	Carpeta
Folder or file	Carpeta o archivo
Follow the installer. When it has finished, this carries on by itself.	Siga el instalador. Cuando termine, esto sigue solo.
Follow the steps in its own uninstaller if one opens.	Siga los pasos de su propio desinstalador si se abre uno.
Font cache reset	Restablecimiento de la caché de fuentes
Font cache reset ({0} file(s) removed). Restart Windows so every program picks up the fresh cache.	Caché de fuentes restablecida ({0} archivo(s) quitado(s)). Reinicie Windows para que todos los programas usen la caché nueva.
For a program that is already gone, broken or will not uninstall. Type its name, then review the leftovers before anything is deleted.	Para un programa que ya no está, está dañado o no se deja desinstalar. Escriba su nombre y revise los restos antes de que se borre nada.
For experts	Para expertos
Force stop now	Detener a la fuerza ahora
Forced	Forzado
Forced Uninstall	Desinstalación forzada
Forced uninstall...	Desinstalación forzada...
Forced uninstaller	Desinstalador forzado
Free space on {0} {1}% ({2} of {3})	Espacio libre en {0} {1} % ({2} de {3})
Free try - pick one category, then press Scan.	Prueba gratis - elija una categoría y presione Analizar.
Free try - this is the category you picked.	Prueba gratis - esta es la categoría que eligió.
Free try - you picked this category already.	Prueba gratis - ya eligió esta categoría.
Free up memory	Liberar memoria
Free up memory (Boost)	Liberar memoria (Boost)
Freed about {0} of memory from {1} program(s). Nothing was closed. Free memory is now {2} of {3}.	Se liberaron unos {0} de memoria de {1} programa(s). No se cerró nada. La memoria libre ahora es {2} de {3}.
Freed {0} by deleting the AI model downloaded by {1}. If "turn off" is not also done for that browser, it downloads the model again.	Se liberaron {0} al borrar el modelo de IA descargado por {1}. Si no se hace también "desactivar" para ese navegador, vuelve a descargar el modelo.
From:  {0}	Desde:  {0}
From: {0}	Desde: {0}
Full	Completo
Full cleanup: Safe plus Windows Disk Cleanup and game launcher caches.	Limpieza completa: Seguro más el Liberador de espacio en disco de Windows y las cachés de lanzadores de juegos.
Full path to program's file or folder:	Ruta completa al archivo o la carpeta del programa:
Full scan	Análisis completo
Full scan:	Análisis completo:
Full scan: never - overdue	Análisis completo: nunca - atrasado
Full scan: {0} - due in {1}	Análisis completo: {0} - toca en {1}
Full scan: {0} - next in {1}	Análisis completo: {0} - el próximo en {1}
Full scan: {0} - overdue by {1}	Análisis completo: {0} - atrasado por {1}
GIF image	Imagen GIF
Game launcher caches	Cachés de lanzadores de juegos
Games rebuild these by themselves	Los juegos los vuelven a crear solos
Gemini and AI Mode are now off in Chrome. Close Chrome completely and open it again.	Gemini y el Modo IA ya están desactivados en Chrome. Cierre Chrome por completo y vuelva a abrirlo.
Gemini in Gmail, AI in Zoom, Copilot in Word and Excel, and the Edge Copilot button are settings the Cleaner cannot read, so they are not listed.	Gemini en Gmail, la IA en Zoom, Copilot en Word y Excel, y el botón Copilot de Edge son ajustes que el Cleaner no puede leer, así que no aparecen en la lista.
Getting Microsoft's Windows ADK. Microsoft's installer opens - follow it (keep Deployment Tools ticked).	Obteniendo el Windows ADK de Microsoft. Se abre el instalador de Microsoft - sígalo (deje marcadas las Herramientas de implementación).
Getting Microsoft's Windows PE add-on. Microsoft's installer opens - follow it.	Obteniendo el complemento Windows PE de Microsoft. Se abre el instalador de Microsoft - sígalo.
Getting the new version of the DRDirect Uninstaller Program.	Obteniendo la nueva versión del programa DRDirect Uninstaller.
Gmail settings are open in the web browser. Sign in if asked, tick the Smart features boxes, then click Save changes at the bottom of the page.	La configuración de Gmail está abierta en el navegador. Inicie sesión si se lo pide, marque las casillas de Funciones inteligentes y haga clic en Guardar cambios al final de la página.
Gmail settings are open in the web browser. Sign in if asked, untick the Smart features boxes, then click Save changes at the bottom of the page.	La configuración de Gmail está abierta en el navegador. Inicie sesión si se lo pide, desmarque las casillas de Funciones inteligentes y haga clic en Guardar cambios al final de la página.
Gmail, Zoom, Word and Excel and the Edge button cannot be read from here.	Gmail, Zoom, Word y Excel y el botón de Edge no se pueden leer desde aquí.
Gmail: turn Gemini back on	Gmail: volver a activar Gemini
Gmail: turn off Gemini	Gmail: desactivar Gemini
Go	Ir
Go all the way up to the top of the page	Subir hasta el principio de la página
Go back	Volver
Good	Bien
Google Drive cache	Caché de Google Drive
Graphics	Gráficos
Graphics shader cache	Caché de sombreadores gráficos
Group	Grupo
Groups	Grupos
Groups of identical files	Grupos de archivos idénticos
Guided	Guiado
HEIC photo	Foto HEIC
HEIF photo	Foto HEIF
HERE IS WHAT WILL CHANGE	ESTO ES LO QUE VA A CAMBIAR
HISTORY & UNDO	HISTORIAL Y DESHACER
Hardware	Hardware
Health	Salud
Health check	Revisión de salud
Healthy	Saludable
Help me write	Ayúdame a escribir
Here is what will change. Nothing has run yet.	Esto es lo que va a cambiar. Todavía no se ha ejecutado nada.
Hibernate	Hibernación
Hibernate and Fast Startup are back on.	La Hibernación y el Inicio rápido están activados otra vez.
Hibernate and Fast Startup are off and the hibernation file was removed. Sleep still works. Use "Turn Hibernate back on" to undo this.	La Hibernación y el Inicio rápido están desactivados y se quitó el archivo de hibernación. La Suspensión sigue funcionando. Use "Volver a activar la Hibernación" para deshacerlo.
Hibernate is already off on this PC	La Hibernación ya está desactivada en esta PC
Hibernate saves your session to a file on C: so Windows can start fast. Turn it off to free several GB, or back on again. Pick one: they undo each other.	La Hibernación guarda su sesión en un archivo en C: para que Windows arranque rápido. Desactívela para liberar varios GB, o vuelva a activarla. Elija una: se deshacen entre sí.
Hibernate was NOT turned on. It needs about {0} free on {1}, and only {2} is free. Use Sleep instead (Start, Power, Sleep): it needs no disk space and wakes up fast.	La Hibernación NO se activó. Necesita unos {0} libres en {1}, y solo hay {2} libres. Use la Suspensión en su lugar (Inicio, Energía, Suspender): no necesita espacio en disco y despierta rápido.
Hibernation file (frees several GB)	Archivo de hibernación (libera varios GB)
Hidden Recycle Bin folders	Carpetas ocultas de la Papelera de reciclaje
Hide programs published by Microsoft	Ocultar los programas publicados por Microsoft
Hide published by Microsoft	Ocultar los publicados por Microsoft
Highlight certified uninstallers	Resaltar los desinstaladores certificados
Highlight certified, missing and special uninstallers	Resaltar los desinstaladores certificados, faltantes y especiales
Highlight missing uninstallers	Resaltar los desinstaladores faltantes
Highlight special uninstallers	Resaltar los desinstaladores especiales
History	Historial
History refresh warning: {0}	Aviso al actualizar el historial: {0}
History, icons and autofill only - nothing is deleted	Solo historial, iconos y autorrelleno - no se borra nada
Hitting it with a very small hammer...	Dándole con un martillito muy pequeño...
Home	Inicio
Hosts file blocks {0} site(s). That is normal if you or a blocker added them.	El archivo hosts bloquea {0} sitio(s). Es normal si usted o un bloqueador los agregó.
Hosts file sends a site somewhere else: {0}	El archivo hosts manda un sitio a otro lugar: {0}
Hosts file: no redirects to other addresses.	Archivo hosts: no hay redirecciones a otras direcciones.
I clear the junk, fix what is broken and give your PC a good tune-up, and I really am trying to make it last longer. I am not perfect, you know, but I am doing my best to keep it alive. But sometimes I have to say what nobody wants to hear: an old PC can only do so much.	Yo quito la basura, arreglo lo que está roto y le doy a su PC un buen ajuste, y de verdad trato de que dure más. No soy perfecto, ¿sabe?, pero hago lo mejor que puedo para mantenerla viva. Pero a veces tengo que decir lo que nadie quiere oír: una PC vieja no puede dar más de lo que da.
I have looked at these files and agree to remove the ticked duplicates	Revisé estos archivos y estoy de acuerdo en quitar los duplicados marcados
I reviewed this plan and approve the selected changes.	Revisé este plan y apruebo los cambios seleccionados.
I will restart myself, when I am ready	Yo mismo reiniciaré, cuando esté listo
Icon cache	Caché de iconos
If it did not do the job, or you want your PC spotless, use DRDirect PC Cleaner for a deeper clean-up.	Si no resolvió el problema, o quiere su PC impecable, use DRDirect PC Cleaner para una limpieza más a fondo.
If the Copilot button still shows on the toolbar, open Edge Settings, search for "Copilot" and switch the button off.	Si el botón de Copilot todavía aparece en la barra de herramientas, abra la Configuración de Edge, busque "Copilot" y desactive el botón.
If you have not done a full scan for a while, please do one. A full scan reads every file, so it is a long scan. You can keep using the PC while it runs, but it may feel slower. Only tick it if you are ready to wait.	Si hace tiempo que no hace un análisis completo, hágalo por favor. Un análisis completo lee cada archivo, así que es un análisis largo. Puede seguir usando la PC mientras funciona, pero puede sentirse más lenta. Márquelo solo si está listo para esperar.
If you press No, the red and blue lights stay on until the scan is done.	Si presiona No, las luces roja y azul se quedan encendidas hasta que termine el análisis.
Ignore files smaller than	Omitir archivos de menos de
Image file:      {0}	Archivo de imagen:      {0}
Image:  {0}	Imagen:  {0}
Imaging	Imágenes
Improve inking and typing	Mejorar la escritura a mano y con el teclado
In 10 minutes after it finishes	10 minutos después de que termine
In 5 minutes after it finishes	5 minutos después de que termine
In it: accept the licence, choose USB flash drive, then pick your USB stick of 8 GB or more.	Allí: acepte la licencia, elija Unidad flash USB y después elija su memoria USB de 8 GB o más.
In use now: {0} of {1} ({2}%).	En uso ahora: {0} de {1} ({2} %).
Include OneDrive / Google Drive / iCloud files	Incluir archivos de OneDrive / Google Drive / iCloud
Include cloud files from	Incluir archivos en la nube de
Include subfolders	Incluir subcarpetas
Included with a full code. The free try covers the Safe scan.	Incluido con un código completo. La prueba gratis cubre el análisis Seguro.
Info	Información
Information	Información
Inking & typing personalization	Personalización de escritura a mano y con teclado
Install Date	Fecha de instalación
Install a program (with tracking)...	Instalar un programa (con seguimiento)...
Install date	Fecha de instalación
Install folder	Carpeta de instalación
Install it now? The Cleaner downloads Microsoft's own installer (about 20 MB) from aka.ms/getwinget, installs it, then continues.	¿Instalarlo ahora? El Cleaner descarga el instalador de Microsoft (unos 20 MB) desde aka.ms/getwinget, lo instala y después continúa.
Install records (*.txt)|*.txt	Registros de instalación (*.txt)|*.txt
Install these from Settings, Windows Update, Advanced options, Optional updates. This app does not install them.	Instálelas desde Configuración, Windows Update, Opciones avanzadas, Actualizaciones opcionales. Esta aplicación no las instala.
Install with tracking	Instalar con seguimiento
Installed	Instalado
Installed (with warnings)	Instalado (con avisos)
Installed in the last 30 days (check you recognise them):	Instalados en los últimos 30 días (compruebe que los reconoce):
Installed memory	Memoria instalada
Installed on	Instalado el
Installer	Instalador
Installing the update	Instalando la actualización
Installing winget from Microsoft in a console window. It then runs the update by itself.	Instalando winget desde Microsoft en una ventana de consola. Después ejecuta la actualización solo.
Installing winget...	Instalando winget...
Installs a program and records everything it adds, so it can be fully removed later.	Instala un programa y anota todo lo que agrega, para poder quitarlo por completo más tarde.
Installs the Recall feature in Windows again. Takes effect after a restart.	Vuelve a instalar la función Recall en Windows. Se aplica después de reiniciar.
Invert the ticks	Invertir las marcas
It also installs PowerShell 7 and Windows Terminal if this PC does not have them.	También instala PowerShell 7 y Windows Terminal si esta PC no los tiene.
It cannot be undone.	No se puede deshacer.
It cannot be undone. Files, programs, passwords and logins are not touched.	No se puede deshacer. Los archivos, programas, contraseñas e inicios de sesión no se tocan.
It did not finish: {0}	No terminó: {0}
It erases every trace of the websites you have visited, in every browser, and wipes the free space so nothing can be recovered.	Borra todo rastro de los sitios web que ha visitado, en todos los navegadores, y borra el espacio libre para que no se pueda recuperar nada.
It happens to every PC, and to all of us. As we get older, we get slower too. We all take longer to get going in the morning, we all forget things for no reason, and we all groan when someone asks too much at once.	Le pasa a todas las PC, y a todos nosotros. Cuando nos ponemos viejos, también nos ponemos más lentos. Todos tardamos más en arrancar por la mañana, todos olvidamos cosas sin razón, y todos nos quejamos cuando alguien nos pide demasiado a la vez.
It is done.	Está hecho.
It is installed, and has its own activation code. Open it now to enter that code?	Está instalado y tiene su propio código de activación. ¿Abrirlo ahora para escribir ese código?
It needs a {0} ISO file on this PC. Microsoft's Media Creation Tool can make one: choose ISO file in it.	Necesita un archivo ISO de {0} en esta PC. La Herramienta de creación de medios de Microsoft puede hacer uno: elija allí Archivo ISO.
It passed last time. A week has gone by, so it is time to check again.	Pasó la última vez. Ya pasó una semana, así que es hora de revisar otra vez.
It ran for {0} before it stopped.	Funcionó durante {0} antes de detenerse.
It will show "Managed by your organization" - that is what keeps the AI off. "Turn back on" removes it.	Mostrará "Administrado por su organización" - eso es lo que mantiene la IA desactivada. "Volver a activar" lo quita.
Item path	Ruta del elemento
Items	Elementos
Its leftovers are still looked for next.	A continuación se buscan sus restos.
Its logs in {0}	Sus registros en {0}
Its settings, logs and the DRDirect Uninstaller in {0}	Sus ajustes, registros y el DRDirect Uninstaller en {0}
Its uninstaller is missing ({0}). Use the Forced uninstaller to remove what is left of it.	Falta su desinstalador ({0}). Use el Desinstalador forzado para quitar lo que queda de él.
JPEG photo	Foto JPEG
Jump lists and recent items	Listas de accesos directos y elementos recientes
KEEP APPS CURRENT	MANTENER LAS APLICACIONES AL DÍA
KEEP THIS ONE	CONSERVAR ESTE
Keep it somewhere safe. If you lose it or it breaks, come back here and make a new one.	Guárdela en un lugar seguro. Si la pierde o se rompe, vuelva aquí y haga una nueva.
Keep the 'DRDirect Uninstaller' folder in the same folder as the Cleaner, then try again.	Deje la carpeta 'DRDirect Uninstaller' en la misma carpeta que el Cleaner y vuelva a intentarlo.
Kind	Tipo
Known unwanted program installed: {0}	Programa no deseado conocido instalado: {0}
LAST CLEAN	ÚLTIMA LIMPIEZA
LONG CLEAN-UP	LIMPIEZA LARGA
LONG REPAIR	REPARACIÓN LARGA
LONG SCAN	ANÁLISIS LARGO
LONG TEST	PRUEBA LARGA
Last checked {0}	Última revisión: {0}
Last checked {0}. It needs to be checked again. Click to check.	Última revisión: {0}. Hay que revisarlo otra vez. Haga clic para revisar.
Last checked {0}. It was fine. A week has gone by, so it is time to check again.	Última revisión: {0}. Estaba bien. Ya pasó una semana, así que es hora de revisar otra vez.
Last checked {0}: all good. You can check again any time.	Última revisión: {0}: todo bien. Puede revisar otra vez cuando quiera.
Last checked {0}: something needs attention. Click to check again.	Última revisión: {0}: algo necesita atención. Haga clic para revisar otra vez.
Last done: {0}	Hecho por última vez: {0}
Last time these took	La última vez tardaron
Last time took	La última vez tardó
Last time took ...	La última vez tardó ...
Left behind by an earlier Windows Update fix	Dejado por un arreglo anterior de Windows Update
Left unticked on purpose. Before you tick it yourself on the Cleanup page, make sure you know all your email addresses and passwords, and keep them in a safe place. You may have to sign in again.	Se deja sin marcar a propósito. Antes de marcarlo usted mismo en la página de Limpieza, asegúrese de saber todas sus direcciones de correo y contraseñas, y guárdelas en un lugar seguro. Puede que tenga que volver a iniciar sesión.
Leftover removal	Eliminación de restos
Legend	Leyenda
Leo AI is now off in Brave. Close Brave completely and open it again.	Leo AI ya está desactivado en Brave. Cierre Brave por completo y vuelva a abrirlo.
Life left: about {0}%	Vida restante: aproximadamente {0} %
Life left: not measured for spinning hard drives. Health status and error counts below are what matter.	Vida restante: no se mide en los discos duros giratorios. Lo que importa es el estado de salud y los conteos de errores de abajo.
Life left: this drive does not report it.	Vida restante: este disco no la informa.
List of files and/or registry keys left after uninstallation	Lista de archivos y/o claves del registro que quedaron después de desinstalar
List view settings	Ajustes de la vista de lista
Listing available updates in a console window. Nothing is installed.	Mostrando las actualizaciones disponibles en una ventana de consola. No se instala nada.
Listing files...	Listando archivos...
Listing files... {0} found	Listando archivos... {0} encontrados
Lists the 25 biggest files (over 100 MB) in your user folders so you can decide what to remove. Only looks - nothing is deleted.	Muestra los 25 archivos más grandes (de más de 100 MB) de sus carpetas de usuario para que decida qué quitar. Solo mira - no se borra nada.
Lists the folders, programs and file types Microsoft Defender skips, and points out any that look risky. Nothing is removed - exclusions you added on purpose always stay.	Muestra las carpetas, programas y tipos de archivo que Microsoft Defender omite, y señala los que parecen peligrosos. No se quita nada - las exclusiones que usted agregó a propósito siempre se quedan.
Lists the programs that start with Windows so you can see what slows sign-in. Only looks - nothing is changed.	Muestra los programas que se inician con Windows para que vea qué hace lento el inicio de sesión. Solo mira - no se cambia nada.
Loading the list:	Cargando la lista:
Logs	Registros
Long	Largo
Long-running Windows commands finish before the next task begins.	Los comandos largos de Windows terminan antes de que empiece la siguiente tarea.
Look again	Volver a mirar
Look again, for example after fixing something. Nothing is changed.	Volver a mirar, por ejemplo después de arreglar algo. No se cambia nada.
Look at what the Cleaner did before.	Ver lo que el Cleaner hizo antes.
Look for	Buscar
Look for a newer version of the Cleaner	Buscar una versión más nueva del Cleaner
Look for a newer version of the Cleaner.	Buscar una versión más nueva del Cleaner.
Look for leftovers in all Windows accounts	Buscar restos en todas las cuentas de Windows
Looking at the drive...	Mirando el disco...
Looking for Windows updates...	Buscando actualizaciones de Windows...
Looking for leftovers	Buscando restos
Looking for what was left behind. Please wait...	Buscando lo que quedó. Espere por favor...
Looking through your files.	Revisando sus archivos.
Looks for PHP on this PC (XAMPP, WAMP, Laragon and similar) and tells you if it is open to the PHP2Shell flaw that is being attacked right now. Only looks - nothing is changed.	Busca PHP en esta PC (XAMPP, WAMP, Laragon y parecidos) y le dice si está expuesto a la falla PHP2Shell que se está atacando ahora mismo. Solo mira - no se cambia nada.
Looks for signs of a failing power supply or a PC that runs too hot: unexpected shutdowns, hardware errors, temperature and heat slowdowns in the last 30 days. Heat is also a common cause of lag in games. It can only point to a likely cause, such as dust or a tired power supply. Nothing is changed.	Busca señales de una fuente de alimentación que falla o de una PC que se calienta demasiado: apagados inesperados, errores de hardware, temperatura y bajones por calor en los últimos 30 días. El calor también es una causa común de lentitud en los juegos. Solo puede señalar una causa probable, como polvo o una fuente de alimentación gastada. No se cambia nada.
Looks for signs of a failing power supply, dust or a PC that runs too hot	Busca señales de una fuente de alimentación que falla, polvo o una PC que se calienta demasiado
Looks for signs of spyware and adware and shows a list. Nothing is ever changed or removed, because some of these can be normal on your PC.	Busca señales de programas espía y de publicidad y muestra una lista. Nunca se cambia ni se quita nada, porque algunos pueden ser normales en su PC.
Lost it or broken later? Come back here and make a new one.	¿La perdió o se rompió después? Vuelva aquí y haga una nueva.
Lost it or broken? Make a new one here, any time.	¿La perdió o se rompió? Haga una nueva aquí, cuando quiera.
MAX  -  fastest (bigger file)	MÁX  -  lo más rápido (archivo más grande)
MEDIUM SCAN	ANÁLISIS MEDIO
MEGA cache	Caché de MEGA
MIDI music	Música MIDI
MKV video	Video MKV
MPEG video	Video MPEG
MS Tools	Herramientas MS
Made a mistake? Click "Undo last removal" within {0} hours to put everything back.	¿Se equivocó? Haga clic en "Deshacer la última desinstalación" antes de {0} horas para volver a ponerlo todo.
Maintenance complete	Mantenimiento terminado
Maintenance finished with warnings	El mantenimiento terminó con avisos
Maintenance finished, but the report could not be saved: {0}	El mantenimiento terminó, pero no se pudo guardar el informe: {0}
Maintenance finished. No report path was returned.	El mantenimiento terminó. No se devolvió la ruta del informe.
Maintenance progress	Avance del mantenimiento
Make a Windows 11 install USB?	¿Hacer una USB de instalación de Windows 11?
Make and model	Marca y modelo
Make my PC cleaner	Dejar mi PC más limpia
Makes a USB stick that can start this PC even when Windows will not start, so you can still copy, save or put back your drive.	Hace una memoria USB que puede arrancar esta PC aunque Windows no arranque, para que pueda seguir copiando, guardando o volviendo a poner su disco.
Makes a Windows 11 install USB with Microsoft's own Media Creation Tool. Needs a USB stick of at least 8 GB. Everything on that stick is erased.	Hace una USB de instalación de Windows 11 con la Herramienta de creación de medios de Microsoft. Necesita una memoria USB de al menos 8 GB. Se borra todo lo que hay en esa memoria.
Makes an exact copy of one drive on another drive: Windows, programs and files. Only the used parts are copied, so it is fast.	Hace una copia exacta de un disco en otro disco: Windows, programas y archivos. Solo se copian las partes usadas, así que es rápido.
Makes sure a backup file is complete and not damaged. Nothing is changed.	Comprueba que un archivo de copia de seguridad esté completo y no dañado. No se cambia nada.
Making a Rescue USB ERASES the USB stick you pick. Everything on it now (files, photos, documents) will be deleted and cannot be brought back.	Hacer una USB de rescate BORRA la memoria USB que elija. Todo lo que tiene ahora (archivos, fotos, documentos) se borrará y no se podrá recuperar.
Making a Windows restore point first, so this can be undone...	Haciendo primero un punto de restauración de Windows, para que esto se pueda deshacer...
Making the Rescue system failed (DISM code {0}). Nothing was changed on the USB.	Falló la creación del sistema de rescate (código DISM {0}). No se cambió nada en la USB.
Making the Rescue system failed (copype). Nothing was changed on the USB.	Falló la creación del sistema de rescate (copype). No se cambió nada en la USB.
Making the Rescue system: adding the DRDirect Rescue app...	Haciendo el sistema de rescate: agregando la aplicación DRDirect Rescue...
Making the Rescue system: adding {0}...	Haciendo el sistema de rescate: agregando {0}...
Making the Rescue system: saving it...	Haciendo el sistema de rescate: guardándolo...
Making the Rescue system: the base...	Haciendo el sistema de rescate: la base...
Manage large files	Administrar los archivos grandes
Managed by your organization	Administrado por su organización
Manufacturer	Fabricante
Many startup programs can slow sign-in.	Muchos programas de inicio pueden hacer lento el inicio de sesión.
Max 3D	3D Máx
Medium	Medio
Memory	Memoria
Memory (RAM): NO PROBLEMS FOUND	Memoria (RAM): NO SE ENCONTRARON PROBLEMAS
Memory (RAM): PROBLEM FOUND	Memoria (RAM): SE ENCONTRÓ UN PROBLEMA
Memory (RAM): SERIOUS PROBLEM	Memoria (RAM): PROBLEMA GRAVE
Memory dump files	Archivos de volcado de memoria
Memory in use: {0}% ({1} free of {2})	Memoria en uso: {0} % ({1} libres de {2})
Memory is almost full. Close programs you are not using, or use "Free up memory (Boost)".	La memoria está casi llena. Cierre los programas que no esté usando, o use "Liberar memoria (Boost)".
Memory is nearly full. Run "Free up memory" or close programs you are not using.	La memoria está casi llena. Ejecute "Liberar memoria" o cierre los programas que no esté usando.
Memory stick	Módulo de memoria
Memory test	Prueba de memoria
Memory test (Windows Memory Diagnostic)	Prueba de memoria (Diagnóstico de memoria de Windows)
Menu error:	Error del menú:
Message	Mensaje
Microsoft 365 Copilot app	Aplicación Microsoft 365 Copilot
Microsoft 365 Copilot app: uninstall completely	Aplicación Microsoft 365 Copilot: desinstalar por completo
Microsoft Defender is not available on this PC, so there are no Defender exclusions to check.	Microsoft Defender no está disponible en esta PC, así que no hay exclusiones de Defender que revisar.
Microsoft Defender real-time protection	Protección en tiempo real de Microsoft Defender
Microsoft Store cache	Caché de Microsoft Store
Microsoft has no newer drivers for this PC.	Microsoft no tiene controladores más nuevos para esta PC.
Microsoft's Media Creation Tool could not be downloaded.	No se pudo descargar la Herramienta de creación de medios de Microsoft.
Microsoft's Media Creation Tool could not be opened: {0}	No se pudo abrir la Herramienta de creación de medios de Microsoft: {0}
Microsoft's Media Creation Tool is opening (click Yes if Windows asks).	Se está abriendo la Herramienta de creación de medios de Microsoft (haga clic en Sí si Windows lo pregunta).
Microsoft's Media Creation Tool is still downloading. It opens by itself when it is ready.	La Herramienta de creación de medios de Microsoft todavía se está descargando. Se abre sola cuando esté lista.
Microsoft's Media Creation Tool only makes Windows 11 USBs for 64-bit Intel and AMD PCs, and this PC is not one.	La Herramienta de creación de medios de Microsoft solo hace USB de Windows 11 para PC Intel y AMD de 64 bits, y esta PC no es una de ellas.
Microsoft's Media Creation Tool will be downloaded from Microsoft and opened. In it:	La Herramienta de creación de medios de Microsoft se descargará desde Microsoft y se abrirá. Allí:
Microsoft's Windows ADK (Deployment Tools) was not installed, so the Rescue system could not be made. Nothing was changed on the USB.	El Windows ADK de Microsoft (Herramientas de implementación) no se instaló, así que no se pudo hacer el sistema de rescate. No se cambió nada en la USB.
Microsoft's Windows PE add-on was not installed, so the Rescue system could not be made. Nothing was changed on the USB.	El complemento Windows PE de Microsoft no se instaló, así que no se pudo hacer el sistema de rescate. No se cambió nada en la USB.
Microsoft's licence terms for the updates are accepted, the same as Windows Update in Settings does.	Se aceptan los términos de licencia de Microsoft para las actualizaciones, igual que lo hace Windows Update en Configuración.
Microsoft's tool then downloads Windows, so it needs the internet.	Después la herramienta de Microsoft descarga Windows, así que necesita Internet.
Missing	Falta
Missing control {0}	Falta el control {0}
Missing uninstaller	Falta el desinstalador
Model	Modelo
Model: unknown - this dock does not let Windows ask the drive inside its make and model.	Modelo: desconocido - esta base no deja que Windows le pregunte al disco de dentro su marca y modelo.
More above	Más arriba
More below	Más abajo
More info - click here	Más información - haga clic aquí
More options: choose how deep to clean, and see recent changes	Más opciones: elija qué tan a fondo limpiar, y vea los cambios recientes
More than one USB flash drive is plugged in. Pick the one to use.	Hay más de una memoria USB conectada. Elija la que va a usar.
More tools below	Más herramientas abajo
Motherboard	Placa base
Motherboard and BIOS	Placa base y BIOS
Motherboard drivers	Controladores de la placa base
Move ticked duplicates to Recycle Bin	Mover los duplicados marcados a la Papelera de reciclaje
Moved to Recycle Bin	Movido a la Papelera de reciclaje
Moved {0} duplicates to the Recycle Bin, freeing {1}{2}	Se movieron {0} duplicados a la Papelera de reciclaje, y se liberaron {1}{2}
Music	Música
Music & audio	Música y audio
My Games	Mis juegos
My goal is simple: to make Windows run better on every PC.	Mi objetivo es sencillo: que Windows funcione mejor en todas las PC.
NEEDS UPDATE	HAY QUE ACTUALIZAR
NEW RESCUE USB	NUEVA USB DE RESCATE
NEW UPDATE	NUEVA ACTUALIZACIÓN
NO PROBLEMS FOUND	NO SE ENCONTRARON PROBLEMAS
NO PROBLEMS FOUND: every PHP install found has the fix. Nothing was changed.	NO SE ENCONTRARON PROBLEMAS: todas las instalaciones de PHP encontradas tienen el arreglo. No se cambió nada.
NO PROBLEMS REPORTED	NO SE INFORMARON PROBLEMAS
NVMe SSD speed	Velocidad del SSD NVMe
Name	Nombre
Network	Red
Network reset	Restablecimiento de red
New update	Nueva actualización
Next	Siguiente
Nikon RAW photo	Foto RAW de Nikon
No	No
No AI models on this PC	No hay modelos de IA en esta PC
No AI that the Cleaner can switch off is still on.	No queda activada ninguna IA que el Cleaner pueda desactivar.
No AI that the Cleaner can switch off was found. Nothing was changed.	No se encontró ninguna IA que el Cleaner pueda desactivar. No se cambió nada.
No GPT partition table was found.	No se encontró ninguna tabla de particiones GPT.
No NTFS partition was found on the source drive to make smaller.	No se encontró ninguna partición NTFS en el disco de origen para hacerla más pequeña.
No PC lock key.	No hay clave de bloqueo de la PC.
No PHP was found on this PC, so the PHP security flaw (PHP2Shell) cannot be used against it. Nothing was changed.	No se encontró PHP en esta PC, así que la falla de seguridad de PHP (PHP2Shell) no se puede usar contra ella. No se cambió nada.
No Steam or Epic launcher caches were found on this PC.	No se encontraron cachés de los lanzadores Steam ni Epic en esta PC.
No USB stick was found.	No se encontró ninguna memoria USB.
No additional tasks were started.	No se iniciaron tareas adicionales.
No component store corruption detected	No se detectó daño en el almacén de componentes
No developer tool caches were found on this PC.	No se encontraron cachés de herramientas de desarrollo en esta PC.
No downloaded AI models were found. Nothing was deleted.	No se encontraron modelos de IA descargados. No se borró nada.
No drives reported health information. This can happen with some USB and RAID controllers. Nothing was changed.	Ningún disco informó datos de salud. Esto puede pasar con algunos controladores USB y RAID. No se cambió nada.
No duplicates found	No se encontraron duplicados
No exact duplicates found.	No se encontraron duplicados exactos.
No files over 100 MB were found in your user folders. Nothing was changed.	No se encontraron archivos de más de 100 MB en sus carpetas de usuario. No se cambió nada.
No font cache folder was found. Nothing was changed.	No se encontró ninguna carpeta de caché de fuentes. No se cambió nada.
No graphics shader caches were found on this PC.	No se encontraron cachés de sombreadores gráficos en esta PC.
No maintenance reports yet.	Todavía no hay informes de mantenimiento.
No memory for the copy buffer.	No hay memoria para el búfer de copia.
No other drive to save on.	No hay otro disco donde guardar.
No overheating, no sudden shut-offs, no hardware problems, no programs crashing again and again, and no failed Windows updates in the last 30 days. Nothing to worry about.	Ni recalentamiento, ni apagados repentinos, ni problemas de hardware, ni programas que se cierran una y otra vez, ni actualizaciones de Windows fallidas en los últimos 30 días. Nada de qué preocuparse.
No path given.	No se dio ninguna ruta.
No problems found. Nothing was changed on this PC.	No se encontraron problemas. No se cambió nada en esta PC.
No programs are set to start with Windows from the usual places. Nothing was changed.	No hay programas configurados para iniciarse con Windows desde los lugares habituales. No se cambió nada.
No restore point was saved (System Restore may be off). The Cleaner keeps its own backups of the settings it changes.	No se guardó ningún punto de restauración (puede que Restaurar sistema esté desactivado). El Cleaner guarda sus propias copias de los ajustes que cambia.
No restore point:	No hay punto de restauración:
No scan yet	Todavía no hay análisis
No steps are available on this PC.	No hay pasos disponibles en esta PC.
No subfolders in here.	No hay subcarpetas aquí.
No supported web browser was found. Nothing was changed.	No se encontró ningún navegador compatible. No se cambió nada.
No task events were returned.	No se devolvieron eventos de tareas.
No: a normal backup (it can only go back onto a drive as big as this one).	No: una copia de seguridad normal (solo se puede volver a poner en un disco tan grande como este).
None	Ninguno
None of these are installed on this PC. Install the app for a service and sign in - signing in on its website is not enough.	Ninguno de estos está instalado en esta PC. Instale la aplicación de un servicio e inicie sesión - iniciar sesión en su sitio web no basta.
Normal	Normal
Not a full path:	No es una ruta completa:
Not checked	No revisado
Not checked yet	Todavía no revisado
Not checked yet. Click to check.	Todavía no revisado. Haga clic para revisar.
Not done	No hecho
Not done yet	Todavía no hecho
Not enough room on the USB for Windows: it needs {0} GB and has {1} GB. Use a USB of 16 GB or more.	No hay espacio suficiente en la USB para Windows: necesita {0} GB y tiene {1} GB. Use una USB de 16 GB o más.
Not included with this licence. Contact DRDirect for a code.	No incluido con esta licencia. Pida un código a DRDirect.
Not installed on this PC:	No instalado en esta PC:
Not installed.	No instalado.
Not registered with Windows	No registrado en Windows
Not removed, backup failed:	No se quitó, falló la copia de seguridad:
Not reported	No informado
Not signed	No firmado
Not timed yet	Todavía sin tiempo medido
Not timed yet - press here	Todavía sin tiempo medido - presione aquí
Not timed yet on this PC - the exact time shows after the first run.	Todavía sin tiempo medido en esta PC - el tiempo exacto aparece después de la primera vez.
Not verified	No verificado
Not yet	Todavía no
Notepad	Bloc de notas
Notepad already opens empty	El Bloc de notas ya se abre vacío
Notepad brings back old notes when it opens	El Bloc de notas trae de vuelta notas viejas al abrirse
Notepad is not set up on this PC	El Bloc de notas no está configurado en esta PC
Notepad is not set up on this PC. Nothing to change.	El Bloc de notas no está configurado en esta PC. No hay nada que cambiar.
Notepad opens empty	El Bloc de notas se abre vacío
Notepad will bring back your last notes when it opens.	El Bloc de notas traerá de vuelta sus últimas notas al abrirse.
Nothing from "{0}" is left on this PC.	No queda nada de "{0}" en esta PC.
Nothing has been run on this PC yet. Analysis and cleanup results will be listed here.	Todavía no se ha ejecutado nada en esta PC. Aquí aparecerán los resultados de los análisis y las limpiezas.
Nothing has moved for {0} min. The drive is not answering - it may have damaged areas, or a USB drive may have been unplugged.	No se ha movido nada en {0} min. El disco no responde - puede tener zonas dañadas, o puede que se haya desconectado un disco USB.
Nothing has run yet.	Todavía no se ha ejecutado nada.
Nothing in that folder is an exact copy of anything else. Try a bigger folder, or lower the size filter.	Nada en esa carpeta es copia exacta de otra cosa. Pruebe con una carpeta más grande, o baje el filtro de tamaño.
Nothing is ever deleted without your say-so	Nunca se borra nada sin su permiso
Nothing reported	Nada informado
Nothing suspicious was found. Nothing was changed. This sweep looks for signs of spyware and adware; keep using the Defender scans too.	No se encontró nada sospechoso. No se cambió nada. Esta revisión busca señales de programas espía y de publicidad; siga usando también los análisis de Defender.
Nothing was changed on this PC.	No se cambió nada en esta PC.
Nothing was changed on this PC. Copy anything you cannot lose to another drive before doing anything else.	No se cambió nada en esta PC. Copie a otro disco todo lo que no pueda perder antes de hacer cualquier otra cosa.
Nothing was changed or removed. Some of these can be normal, so check each one yourself. If you do not recognise a program, remove it with the DRDirect Uninstaller, then run a Defender full scan.	No se cambió ni se quitó nada. Algunos pueden ser normales, así que revise cada uno usted mismo. Si no reconoce un programa, quítelo con el DRDirect Uninstaller y después haga un análisis completo de Defender.
Nothing was changed.	No se cambió nada.
Nothing was changed. Open Microsoft's Windows 11 download page instead?	No se cambió nada. ¿Abrir en su lugar la página de descarga de Windows 11 de Microsoft?
Nothing was removed.	No se quitó nada.
OGG audio	Audio OGG
OGG video	Video OGG
ONLY LOOKS	SOLO MIRA
OPENS A WINDOW - YOU FINISH IT	ABRE UNA VENTANA - USTED LO TERMINA
ORDERED PRESETS	NIVELES ORDENADOS
Off	Desactivado
Off by default. Online-only files are not kept on this PC, so ticking this downloads every one from {0} to compare it.	Desactivado por defecto. Los archivos solo en línea no se guardan en esta PC, así que al marcar esto se descarga cada uno de {0} para compararlo.
Old	Viejo
Old Windows Update backup folders	Carpetas viejas de copias de Windows Update
Old Windows copy; you cannot go back afterwards	Copia vieja de Windows; después no se puede volver atrás
Old restore points	Puntos de restauración viejos
On	Activado
On your main drive	En su disco principal
One click picks every "Turn off", "Remove" and "Delete" below that the Cleaner can do by itself. Claude is always left alone. Gmail, Word and the Edge button each open their own page, so pick those one by one. Nothing runs until you review and confirm.	Un clic elige cada "Desactivar", "Quitar" y "Borrar" de abajo que el Cleaner puede hacer solo. Claude siempre se deja como está. Gmail, Word y el botón de Edge abren cada uno su propia página, así que elíjalos uno por uno. No se ejecuta nada hasta que usted revise y confirme.
One click. We only do the safe things, and we ask you before anything starts.	Un clic. Solo hacemos lo seguro, y le preguntamos antes de empezar cualquier cosa.
One copy is always kept.	Siempre se conserva una copia.
One copy of every file is always kept. Removed duplicates go to the Recycle Bin, so nothing is deleted permanently. Windows system folders, program folders, and hard links are skipped.	Siempre se conserva una copia de cada archivo. Los duplicados quitados van a la Papelera de reciclaje, así que nada se borra para siempre. Se omiten las carpetas del sistema de Windows, las carpetas de programas y los vínculos físicos.
One copy of every file is kept - the green KEEP row is never touched.	Se conserva una copia de cada archivo - la fila verde CONSERVAR nunca se toca.
One quick summary of memory use, free disk space, how long Windows has been running, startup programs and any restart waiting. Nothing is changed.	Un resumen rápido del uso de memoria, el espacio libre en disco, cuánto tiempo lleva Windows encendido, los programas de inicio y cualquier reinicio pendiente. No se cambia nada.
OneDrive cache	Caché de OneDrive
Only files that are 100% identical.	Solo archivos que son 100 % idénticos.
Only looks - nothing is changed. Click Check now and the AI still switched on or installed is listed right here - handy after a Windows or browser update brings something back.	Solo mira - no se cambia nada. Haga clic en Revisar ahora y aquí mismo aparece la IA que sigue activada o instalada - útil después de que una actualización de Windows o del navegador vuelva a traer algo.
Only the data is copied, about {0}. Nothing blank is copied.	Solo se copian los datos, unos {0}. No se copia nada en blanco.
Only the used parts are read (about {0} of {1}).{2}	Solo se leen las partes usadas (unos {0} de {1}).{2}
Only these selected operations will run, in the order shown.	Solo se ejecutarán estas operaciones seleccionadas, en el orden mostrado.
Only useful for diagnosing a specific past crash	Solo sirve para diagnosticar un fallo concreto del pasado
Only {0} is free. Windows needs room to breathe: a drive this full runs slower, and updates and saving files can fail. Please clean it out soon.	Solo quedan {0} libres. Windows necesita espacio para respirar: un disco así de lleno funciona más lento, y pueden fallar las actualizaciones y el guardado de archivos. Por favor, límpielo pronto.
Onto:    {0}	Hacia:    {0}
Onto:  {0}	Hacia:  {0}
Open	Abrir
Open Clean my PC now?	¿Abrir Limpiar mi PC ahora?
Open Clone & Backup: SmartCopy, Secure, Restore and Rescue USB	Abrir Clonar y respaldar: Copia inteligente, Respaldo, Restaurar y USB de rescate
Open DRDirect PC Cleaner	Abrir DRDirect PC Cleaner
Open DRDirect PC Cleaner from its shortcut instead. Don't have it? Contact DRDirect.	Abra DRDirect PC Cleaner desde su acceso directo. ¿No lo tiene? Contacte a DRDirect.
Open Duplicate Finder	Abrir el Duplicate Finder
Open Edge, click the profile picture at the top left and sign in.	Abra Edge, haga clic en la foto de perfil de arriba a la izquierda e inicie sesión.
Open Firefox, click the account button at the top right and sign in to a Mozilla account.	Abra Firefox, haga clic en el botón de cuenta de arriba a la derecha e inicie sesión en una cuenta de Mozilla.
Open file	Abrir el archivo
Open it from its shortcut, or from the DRDirect PC Cleaner. Don't have it? Contact DRDirect.	Ábralo desde su acceso directo, o desde DRDirect PC Cleaner. ¿No lo tiene? Contacte a DRDirect.
Open it from the DRDirect PC Cleaner and enter the key DRDirect gave you.	Ábralo desde DRDirect PC Cleaner y escriba la clave que le dio DRDirect.
Open its folder	Abrir su carpeta
Open reports folder	Abrir la carpeta de informes
Open the Cleaner as administrator and tick "Shred deleted files" to wipe the free space too.	Abra el Cleaner como administrador y marque "Triturar los archivos borrados" para borrar también el espacio libre.
Open the Cleaner as administrator first - clearing the logs needs it.	Abra primero el Cleaner como administrador - borrar los registros lo necesita.
Open the Cleaner from its own folder, or use its Remove programs button to open this window next time.	Abra el Cleaner desde su propia carpeta, o use su botón Quitar programas para abrir esta ventana la próxima vez.
Open the DRDirect Uninstaller Program to remove programs you no longer want	Abrir el programa DRDirect Uninstaller para quitar los programas que ya no quiere
Open the containing folder with this file highlighted	Abrir la carpeta que lo contiene con este archivo resaltado
Open the {0} drivers page for this board	Abrir la página de controladores de {0} para esta placa
Open this file so you can see exactly what it is	Abrir este archivo para ver exactamente qué es
Open {0}, click the profile picture at the top right and sign in.	Abra {0}, haga clic en la foto de perfil de arriba a la derecha e inicie sesión.
Opening Microsoft's download page instead. Click the first "Download now" button (Windows 11 Setup Wizard).	Abriendo en su lugar la página de descarga de Microsoft. Haga clic en el primer botón "Descargar ahora" (Asistente de instalación de Windows 11).
Opening Microsoft's download page so you can install it by hand.	Abriendo la página de descarga de Microsoft para que lo instale a mano.
Opening Windows Update in Settings instead.	Abriendo en su lugar Windows Update en Configuración.
Opening the Cleaner...	Abriendo el Cleaner...
Opening the Duplicate Finder so you can enter its code.	Abriendo el Duplicate Finder para que escriba su código.
Opening the Windows ISO...	Abriendo la ISO de Windows...
Opens Edge so you can change its search engine from Bing to Google: Settings, search for "search engine", then pick Google under "Search engine used in the address bar". Edge keeps this choice to itself, so the last click is yours.	Abre Edge para que cambie su motor de búsqueda de Bing a Google: Configuración, busque "motor de búsqueda" y elija Google en "Motor de búsqueda que se usa en la barra de direcciones". Edge guarda esta opción para sí mismo, así que el último clic es suyo.
Opens Edge so you can pick Microsoft Bing as its search engine again.	Abre Edge para que vuelva a elegir Microsoft Bing como motor de búsqueda.
Opens Edge so you can switch off the Copilot button on the toolbar: Settings, search for Copilot, switch the button off. The newest Edge keeps this switch to itself, so the last click is yours.	Abre Edge para que desactive el botón de Copilot de la barra de herramientas: Configuración, busque Copilot, desactive el botón. El Edge más nuevo guarda este interruptor para sí mismo, así que el último clic es suyo.
Opens Edge so you can switch the Copilot button back on.	Abre Edge para que vuelva a activar el botón de Copilot.
Opens Gmail settings in the web browser: untick the Smart features boxes and click Save changes. Google keeps this switch in the Google account, so the last click is yours.	Abre la configuración de Gmail en el navegador: desmarque las casillas de Funciones inteligentes y haga clic en Guardar cambios. Google guarda este interruptor en la cuenta de Google, así que el último clic es suyo.
Opens Gmail settings so you can tick Smart features again.	Abre la configuración de Gmail para que vuelva a marcar Funciones inteligentes.
Opens Microsoft PC Manager, or its Microsoft Store page if it is not installed	Abre Microsoft PC Manager, o su página de Microsoft Store si no está instalado
Opens Word so you can switch Copilot off: File > Options > Copilot, untick Enable Copilot, then OK. Do the same in Excel and PowerPoint. Office keeps this switch inside each app, so the last click is yours.	Abre Word para que desactive Copilot: Archivo > Opciones > Copilot, desmarque Habilitar Copilot y después Aceptar. Haga lo mismo en Excel y PowerPoint. Office guarda este interruptor dentro de cada aplicación, así que el último clic es suyo.
Opens Word so you can tick Enable Copilot again.	Abre Word para que vuelva a marcar Habilitar Copilot.
Opens Zoom so you can switch AI Companion back on.	Abre Zoom para que vuelva a activar AI Companion.
Opens in its own window.	Se abre en su propia ventana.
Opens the Claude website again in the browsers where the Cleaner blocked it.	Vuelve a abrir el sitio web de Claude en los navegadores donde el Cleaner lo bloqueó.
Opens the Copilot app in the Microsoft Store so you can install it again.	Abre la aplicación Copilot en Microsoft Store para que la vuelva a instalar.
Opens the Microsoft 365 Copilot app in the Microsoft Store so you can install it again.	Abre la aplicación Microsoft 365 Copilot en Microsoft Store para que la vuelva a instalar.
Opens the Windows memory test. It is the thorough way to find faulty RAM, but it needs a restart: Windows asks whether to restart now or at the next start, and the test can take 1 hour or more depending on your system. The Cleaner never restarts the PC by itself.	Abre la prueba de memoria de Windows. Es la forma completa de encontrar RAM defectuosa, pero necesita reiniciar: Windows pregunta si reiniciar ahora o en el próximo arranque, y la prueba puede tardar 1 hora o más según su sistema. El Cleaner nunca reinicia la PC por su cuenta.
Opens the Windows page where Smart App Control is switched on or off. The Cleaner changes nothing itself.	Abre la página de Windows donde se activa o desactiva el Control inteligente de aplicaciones. El Cleaner no cambia nada por sí mismo.
Opens the official Brave download page.	Abre la página oficial de descarga de Brave.
Opens the official ChatGPT download page.	Abre la página oficial de descarga de ChatGPT.
Opens the official Chrome download page.	Abre la página oficial de descarga de Chrome.
Opens the official Claude download page.	Abre la página oficial de descarga de Claude.
Opens the official Firefox download page.	Abre la página oficial de descarga de Firefox.
Opus audio	Audio Opus
Other things you can do	Otras cosas que puede hacer
Owner	Propietario
Owner password	Contraseña del propietario
Owner tools	Herramientas del propietario
PC Cleaner	Limpiador de PC
PC checkup	Revisión de la PC
PDF document	Documento PDF
PHP on this PC needs a security update	PHP en esta PC necesita una actualización de seguridad
PHP security check	Revisión de seguridad de PHP
PNG image	Imagen PNG
PROBLEM FOUND	SE ENCONTRÓ UN PROBLEMA
PROBLEM FOUND: PHP on this PC is open to the PHP2Shell flaw (CVE-2026-109618 / CVE-2026-109619). Update to PHP 8.2.35, 8.3.36, 8.4.27 or 8.5.12 or newer, and keep any PHP web server off the internet until then. Nothing was changed.	SE ENCONTRÓ UN PROBLEMA: PHP en esta PC está expuesto a la falla PHP2Shell (CVE-2026-109618 / CVE-2026-109619). Actualice a PHP 8.2.35, 8.3.36, 8.4.27 u 8.5.12 o más nuevo, y mantenga cualquier servidor web PHP fuera de Internet hasta entonces. No se cambió nada.
PUT IT BACK ON	VOLVER A PONERLO
Packs the files your browsers keep their history, icons and autofill in, so they take less space and search faster. Nothing is deleted. Passwords and cookies are never touched. Close your browsers first - any that are open are skipped.	Compacta los archivos donde sus navegadores guardan el historial, los iconos y el autorrelleno, para que ocupen menos y busquen más rápido. No se borra nada. Las contraseñas y las cookies nunca se tocan. Cierre primero sus navegadores - los que estén abiertos se omiten.
Part of the DRDirect PC Cleaner.	Parte de DRDirect PC Cleaner.
Partly removed (in use?):	Quitado en parte (¿en uso?):
Past results	Resultados anteriores
Paste the code DRDirect sent you, then press Activate.	Pegue el código que le envió DRDirect y presione Activar.
Paste the code DRDirect sent you.	Pegue el código que le envió DRDirect.
Path	Ruta
Pause	Pausar
Paused {0} startup program(s) so the Advanced scan runs on its own: {1}	Se pausaron {0} programa(s) de inicio para que el análisis Avanzado funcione solo: {1}
Paused. Nothing is running now. Press Start to carry on, or Stop to end the scan here.	En pausa. Ahora no se está ejecutando nada. Presione Iniciar para continuar, o Detener para terminar el análisis aquí.
Paused. Press Start to carry on with the next step.	En pausa. Presione Iniciar para seguir con el próximo paso.
Pauses after the step that is running now. Press Start to carry on.	Hace una pausa después del paso que se está ejecutando ahora. Presione Iniciar para continuar.
Pausing after this step...	Pausando después de este paso...
Permanently delete all {0} maintenance report(s)?	¿Borrar para siempre los {0} informe(s) de mantenimiento?
Permanently removes Recycle Bin contents from available fixed drives.	Quita para siempre el contenido de la Papelera de reciclaje de los discos fijos disponibles.
Phone video	Video de teléfono
Photoshop file	Archivo de Photoshop
Pick a folder and press Scan. Every match is proved byte-for-byte before it is shown.	Elija una carpeta y presione Analizar. Cada coincidencia se comprueba byte por byte antes de mostrarse.
Pick a level to see its steps. Nothing has run yet, and you confirm before anything starts.	Elija un nivel para ver sus pasos. Todavía no se ha ejecutado nada, y usted confirma antes de que empiece cualquier cosa.
Pick a program's folder and remove it, even if it isn't in the list.	Elija la carpeta de un programa y quítelo, aunque no esté en la lista.
Pick what you want to do. Each one shows you the steps.	Elija lo que quiere hacer. Cada uno le muestra los pasos.
Pick where to look for duplicates. Subfolders are included.	Elija dónde buscar duplicados. Se incluyen las subcarpetas.
Pictures	Imágenes
Places	Lugares
Plan stopped safely	El plan se detuvo de forma segura
Playlist	Lista de reproducción
Please close {0} and the DRDirect Uninstaller, then click Retry.	Cierre {0} y el DRDirect Uninstaller, y después haga clic en Reintentar.
Please leave this window open - it is working.	Deje esta ventana abierta - está trabajando.
Please read first	Lea esto primero
Please read first  :)	Lea esto primero  :)
Please restart Windows manually from the Start menu.	Reinicie Windows a mano desde el menú Inicio.
Please wait until the cleaning is finished, then open Clone & Backup.	Espere a que termine la limpieza y después abra Clonar y respaldar.
Please wait, I am analyzing your system for better performance, to make DRDirect run better for you...	Espere por favor, estoy analizando su sistema para un mejor rendimiento, para que DRDirect le funcione mejor...
Please wait...	Espere por favor...
Plug in a USB flash drive you do not need.	Conecte una memoria USB que no necesite.
Plug in a USB stick (any size from 1 GB), then press Look again. A new one replaces a lost or broken Rescue USB.	Conecte una memoria USB (de cualquier tamaño desde 1 GB) y presione Volver a mirar. Una nueva reemplaza una USB de rescate perdida o rota.
Plug in a USB stick of at least 8 GB, then press Windows install USB again.	Conecte una memoria USB de al menos 8 GB y presione otra vez USB de instalación de Windows.
Plug in the drive to copy onto.	Conecte el disco donde se va a copiar.
Plug in the drive to restore onto.	Conecte el disco donde se va a restaurar.
Point here to see them all.	Ponga el puntero aquí para verlos todos.
Policies	Directivas
Polishing the pixels...	Puliendo los píxeles...
Power and heat check	Revisión de energía y calor
Power and heat: All good	Energía y calor: Todo bien
Power and heat: Please check this soon	Energía y calor: Revíselo pronto, por favor
Power and heat: Something to check	Energía y calor: Algo que revisar
Power cut while working: {0} time(s).  Spare cells left: {1}%.	Corte de corriente mientras trabajaba: {0} vez/veces.  Celdas de reserva que quedan: {1} %.
Preparing {0} (this takes a while)...	Preparando {0} (esto tarda un rato)...
Preparing…	Preparando…
Press Browse to pick the backup file.	Presione Examinar para elegir el archivo de copia de seguridad.
Press Cancel to keep your PC on.	Presione Cancelar para dejar su PC encendida.
Press Enter to close	Presione Enter para cerrar
Press Enter to close this window	Presione Enter para cerrar esta ventana
Press Show all tools	Presione Ver todo
Press Show all tools.	Presione Ver todo.
Previous Windows installation (Windows.old)	Instalación anterior de Windows (Windows.old)
Problem found: one or more drives need attention	Se encontró un problema: uno o más discos necesitan atención
Processor	Procesador
Processor work, added up over all threads:	Trabajo del procesador, sumado en todos los hilos:
Processor:       {0} threads, {1} used for compressing	Procesador:       {0} hilos, {1} usados para comprimir
Product	Producto
Program	Programa
Program component	Componente del programa
Program name cache (MUICache)	Caché de nombres de programas (MUICache)
Program's exact name:	Nombre exacto del programa:
Programs	Programas
Programs starting with Windows: {0}	Programas que se inician con Windows: {0}
Progress	Avance
Properties	Propiedades
Protected mode	Modo protegido
Protection is on, drives are fine and there is room to spare.	La protección está activada, los discos están bien y hay espacio de sobra.
Proxy settings: none set.	Ajustes de proxy: ninguno configurado.
Publisher	Editor
Put back the {0} items that were removed for "{1}"?	¿Volver a poner los {0} elementos que se quitaron de "{1}"?
Puts a backup file back onto a drive, so the drive is just like it was when you saved it.	Vuelve a poner un archivo de copia de seguridad en un disco, para que el disco quede igual que cuando lo guardó.
Puts back what the last cleanup removed. This only works for 24 hours.	Vuelve a poner lo que quitó la última limpieza. Solo funciona durante 24 horas.
Puts the Adobe Acrobat AI settings back exactly as they were.	Deja los ajustes de IA de Adobe Acrobat exactamente como estaban.
Puts the Brave AI settings back exactly as they were.	Deja los ajustes de IA de Brave exactamente como estaban.
Puts the Chrome AI settings back exactly as they were.	Deja los ajustes de IA de Chrome exactamente como estaban.
Puts the Edge AI settings back exactly as they were.	Deja los ajustes de IA de Edge exactamente como estaban.
Puts the Firefox AI settings back exactly as they were.	Deja los ajustes de IA de Firefox exactamente como estaban.
Puts the Start menu search settings back exactly as they were.	Deja los ajustes de búsqueda del menú Inicio exactamente como estaban.
Puts the Windows AI settings back exactly as they were.	Deja los ajustes de IA de Windows exactamente como estaban.
Puts the ads and suggestions settings back exactly as they were before "Windows 11: turn off ads and suggestions" changed them. Does nothing if that option was never run.	Deja los ajustes de anuncios y sugerencias exactamente como estaban antes de que "Windows 11: desactivar anuncios y sugerencias" los cambiara. No hace nada si esa opción nunca se ejecutó.
Puts the telemetry services, scheduled tasks and policies back exactly as they were before "Turn off Windows telemetry" changed them. Does nothing if that option was never run.	Deja los servicios de telemetría, las tareas programadas y las directivas exactamente como estaban antes de que "Desactivar la telemetría de Windows" los cambiara. No hace nada si esa opción nunca se ejecutó.
Puts the typing settings back exactly as they were before "Stop sending typing data to Microsoft" changed them. Does nothing if that option was never run.	Deja los ajustes de escritura exactamente como estaban antes de que "Dejar de enviar datos de escritura a Microsoft" los cambiara. No hace nada si esa opción nunca se ejecutó.
Putting everything back...	Volviendo a poner todo...
Question	Pregunta
Questionable	Dudoso
Queued and archived crash reports	Informes de errores en cola y archivados
Quick	Rápido
Quick scan	Análisis rápido
Quick scan refused - ignored for 3 days	Análisis rápido rechazado - se ignora durante 3 días
Quick scan:	Análisis rápido:
Quick scan: never - overdue	Análisis rápido: nunca - atrasado
Quick scan: {0} - due in {1}	Análisis rápido: {0} - toca en {1}
Quick scan: {0} - next in {1}	Análisis rápido: {0} - el próximo en {1}
Quick scan: {0} - overdue by {1}	Análisis rápido: {0} - atrasado por {1}
QuickTime video	Video QuickTime
Quiet uninstall	Desinstalación silenciosa
RAR archive	Archivo comprimido RAR
RAW photo	Foto RAW
RECLAIM SPACE	RECUPERAR ESPACIO
RESCUE SYSTEM	SISTEMA DE RESCATE
RESTART REQUIRED	HACE FALTA REINICIAR
Read	Leer
Read each item first. DRDirect is not responsible for what you tick unread.	Lea primero cada elemento. DRDirect no es responsable de lo que usted marque sin leer.
Read head parked {0} times.	Cabezal de lectura estacionado {0} veces.
Read me: a short, friendly note	Léame: una nota corta y amigable
Read the list of programs again	Volver a leer la lista de programas
Reading is the slowest part: the processor waits for the drive to deliver the data.	Leer es la parte más lenta: el procesador espera a que el disco entregue los datos.
Reading the Windows Store apps...	Leyendo las aplicaciones de la Tienda Windows...
Reading the drive	Leyendo el disco
Reading the programs on this PC...	Leyendo los programas de esta PC...
Reads the health information your drives report about themselves, including estimated life left and read errors. Nothing is changed or deleted.	Lee los datos de salud que sus discos informan de sí mismos, incluida la vida restante estimada y los errores de lectura. No se cambia ni se borra nada.
Ready	Listo
Ready to copy onto the smaller drive?	¿Listo para copiar al disco más pequeño?
Ready to copy?	¿Listo para copiar?
Ready to create the Rescue USB on {0}?	¿Listo para crear la USB de rescate en {0}?
Ready to restore?	¿Listo para restaurar?
RealMedia video	Video RealMedia
Rebuilds the Windows font cache. It fixes missing, blank or wrong-looking fonts. Fonts themselves are not touched. A restart is recommended afterwards.	Reconstruye la caché de fuentes de Windows. Arregla fuentes que faltan, salen en blanco o se ven mal. Las fuentes en sí no se tocan. Se recomienda reiniciar después.
Rebuilt automatically as you browse files	Se reconstruye sola mientras usted ve archivos
Recall could not be installed: {0}	No se pudo instalar Recall: {0}
Recall could not be uninstalled: {0}	No se pudo desinstalar Recall: {0}
Recall is not installed on this PC. Nothing was changed.	Recall no está instalado en esta PC. No se cambió nada.
Recall was installed again. Restart Windows to finish.	Recall se volvió a instalar. Reinicie Windows para terminar.
Recall was uninstalled. Restart Windows to finish. Its "Reinstall" button brings it back.	Recall se desinstaló. Reinicie Windows para terminar. Su botón "Reinstalar" lo trae de vuelta.
Recall, Click to Do and the AI in Paint and Notepad: {0}	Recall, Click to Do y la IA de Paint y el Bloc de notas: {0}
Recall, Click to Do, and the AI in Paint and Notepad are now off. They are gone after the restart.	Recall, Click to Do y la IA de Paint y el Bloc de notas ya están desactivados. Desaparecen después de reiniciar.
Recent documents list	Lista de documentos recientes
Recovered once removed	Se recuperó una vez quitado
Recovery	Recuperación
Recycle Bin	Papelera de reciclaje
Recycle Bin contents will be permanently removed.	El contenido de la Papelera de reciclaje se quitará para siempre.
Reference code:	Código de referencia:
Refusing to delete a drive root:	Se niega a borrar la raíz de un disco:
Refusing to wipe the Windows drive.	Se niega a borrar el disco de Windows.
Registry	Registro
Registry entry	Entrada del registro
Regular cleanup: temporary files, browser caches, Recycle Bin, Prefetch, old Windows Update leftovers, and caches Windows rebuilds by itself.	Limpieza normal: archivos temporales, cachés de los navegadores, Papelera de reciclaje, Prefetch, restos viejos de Windows Update, y cachés que Windows vuelve a crear solo.
Reinstall	Reinstalar
Reinstall Brave	Reinstalar Brave
Reinstall Chrome	Reinstalar Chrome
Reinstall Firefox	Reinstalar Firefox
Reinstall the ChatGPT app	Reinstalar la aplicación de ChatGPT
Reinstall the Claude app	Reinstalar la aplicación de Claude
Reinstall the Copilot app	Reinstalar la aplicación de Copilot
Reinstall the Microsoft 365 Copilot app	Reinstalar la aplicación Microsoft 365 Copilot
Release IP address	Liberar la dirección IP
Reload NetBIOS name cache	Recargar la caché de nombres NetBIOS
Reload uninstallers	Recargar los desinstaladores
Reminder: this PC has not been restarted since the last clean, and Windows may still be finishing the changes.	Recordatorio: esta PC no se ha reiniciado desde la última limpieza, y puede que Windows todavía esté terminando los cambios.
Removable	Extraíble
Remove	Quitar
Remove everything DRDirect from this PC?	¿Quitar todo lo de DRDirect de esta PC?
Remove from a folder...	Quitar desde una carpeta...
Remove from the list only	Quitar solo de la lista
Remove selected programs	Quitar los programas seleccionados
Remove the ChatGPT app	Quitar la aplicación de ChatGPT
Remove the Claude app	Quitar la aplicación de Claude
Remove the ticked programs	Quitar los programas marcados
Remove the ticked programs without questions	Quitar los programas marcados sin preguntas
Remove these {0} apps?	¿Quitar estas {0} aplicaciones?
Remove these {0} programs {1}?	¿Quitar estos {0} programas {1}?
Remove this copy	Quitar esta copia
Remove ticked apps	Quitar las aplicaciones marcadas
Remove tracked install	Quitar la instalación con seguimiento
Remove tracked install...	Quitar la instalación con seguimiento...
Remove {0} from this PC?	¿Quitar {0} de esta PC?
Removed website data {0} of {1}.	Se quitaron los datos del sitio web {0} de {1}.
Removed {0} old Windows Update backup folder(s).	Se quitaron {0} carpeta(s) viejas de copias de Windows Update.
Removed {0} older restore point(s); the most recent one was kept.	Se quitaron {0} punto(s) de restauración más viejos; se conservó el más reciente.
Removes SoftwareDistribution.old and catroot2.old, copies left behind by an earlier Windows Update fix. Windows no longer uses them. The Windows Update folders in use are never touched.	Quita SoftwareDistribution.old y catroot2.old, copias que dejó un arreglo anterior de Windows Update. Windows ya no las usa. Las carpetas de Windows Update en uso nunca se tocan.
Removes hidden $Recycle.Bin folders from fixed drives so Windows can rebuild them.	Quita las carpetas ocultas $Recycle.Bin de los discos fijos para que Windows las vuelva a crear.
Removes queued and archived crash reports waiting to be sent to Microsoft.	Quita los informes de errores en cola y archivados que esperan ser enviados a Microsoft.
Removes saved crash dump files (Memory.dmp and Minidump). These are only useful for diagnosing a specific past crash.	Quita los archivos de volcado de fallos guardados (Memory.dmp y Minidump). Solo sirven para diagnosticar un fallo concreto del pasado.
Removes superseded Windows component versions.	Quita las versiones reemplazadas de los componentes de Windows.
Removes temporary files no longer needed by Windows or applications.	Quita los archivos temporales que Windows o las aplicaciones ya no necesitan.
Removes the ChatGPT app, including a regular installed copy. Chats saved in the account are not deleted.	Quita la aplicación de ChatGPT, incluida una copia instalada normal. Los chats guardados en la cuenta no se borran.
Removes the Claude app, including a regular installed copy. Chats saved in the account are not deleted.	Quita la aplicación de Claude, incluida una copia instalada normal. Los chats guardados en la cuenta no se borran.
Removes the Copilot app for every account and stops Windows adding it to new accounts.	Quita la aplicación de Copilot de todas las cuentas e impide que Windows la agregue a cuentas nuevas.
Removes the Microsoft 365 Copilot app for every account. Word, Excel and your documents are not touched.	Quita la aplicación Microsoft 365 Copilot de todas las cuentas. Word, Excel y sus documentos no se tocan.
Removes the Recall feature from Windows altogether. Takes effect after a restart.	Quita por completo la función Recall de Windows. Se aplica después de reiniciar.
Removes the old copy of Windows kept after a big Windows update, using Windows Disk Cleanup. It can free 10-30 GB. You can NOT go back to the earlier Windows afterwards. Windows removes it by itself after about 10 days anyway.	Quita la copia vieja de Windows que queda después de una actualización grande de Windows, con el Liberador de espacio en disco de Windows. Puede liberar de 10 a 30 GB. Después NO podrá volver al Windows anterior. Windows la quita solo de todos modos después de unos 10 días.
Removes the ticked programs quietly, without asking for each one.	Quita los programas marcados en silencio, sin preguntar por cada uno.
Removing	Quitando
Removing leftovers	Quitando los restos
Removing programs	Quitando programas
Removing the leftovers. Everything is backed up first...	Quitando los restos. Primero se hace copia de todo...
Removing what "{0}" added. Everything is backed up first...	Quitando lo que "{0}" agregó. Primero se hace copia de todo...
Removing {0}  ({1} of {2})...	Quitando {0}  ({1} de {2})...
Renew IP address	Renovar la dirección IP
Repair	Reparar
Repairs the Windows component store using DISM RestoreHealth.	Repara el almacén de componentes de Windows con DISM RestoreHealth.
Reports are stored locally and include selected tasks, timestamps, results, warnings, and errors.	Los informes se guardan en esta PC e incluyen las tareas elegidas, las horas, los resultados, los avisos y los errores.
Rescue USB	USB de rescate
Reset IPv4 stack	Restablecer la pila IPv4
Reset IPv6 stack	Restablecer la pila IPv6
Reset Reliability Monitor	Restablecer el Monitor de confiabilidad
Reset Winsock catalog	Restablecer el catálogo de Winsock
Resets Windows Update services, caches, Winsock, and the WinHTTP proxy.	Restablece los servicios y las cachés de Windows Update, Winsock y el proxy de WinHTTP.
Restart failed:	Falló el reinicio:
Restart it yourself when you are ready.	Reinícielo usted mismo cuando esté listo.
Restart later	Reiniciar más tarde
Restart now	Reiniciar ahora
Restart now? Save your open work first.	¿Reiniciar ahora? Guarde primero su trabajo abierto.
Restart the PC to finish installing the updates.	Reinicie la PC para terminar de instalar las actualizaciones.
Restart when done	Reiniciar al terminar
Restore	Restaurar
Restore TCP auto-tuning to normal	Dejar el ajuste automático de TCP en normal
Restore point made: DRDirect Uninstaller is removing {0}	Punto de restauración hecho: DRDirect Uninstaller está quitando {0}
Restore typing settings	Restaurar los ajustes de escritura
Restoring	Restaurando
Results	Resultados
Retry	Reintentar
Return to dashboard	Volver al panel principal
Review maintenance plan	Revisar el plan de mantenimiento
Review selected plan	Revisar el plan seleccionado
Rich text	Texto enriquecido
Right away (10 seconds after it finishes)	Enseguida (10 segundos después de que termine)
Run	Ejecutar
Run 'PHP security check' under Health to see which one.	Ejecute 'Revisión de seguridad de PHP' en Salud para ver cuál.
Run Defender operations independently. Existing exclusions are never removed automatically.	Ejecutar las operaciones de Defender por separado. Las exclusiones existentes nunca se quitan solas.
Run box history	Historial del cuadro Ejecutar
Run selected tasks	Ejecutar las tareas seleccionadas
Run this command	Ejecutar este comando
Running	Funcionando
Running for	Funcionando desde hace
Running maintenance plan	Ejecutando el plan de mantenimiento
Runs one Microsoft Defender full scan and nothing else. It can take a long time.	Hace un solo análisis completo de Microsoft Defender y nada más. Puede tardar mucho.
Runs the Windows Disk Cleanup profile for the C: drive.	Ejecuta el perfil del Liberador de espacio en disco de Windows para el disco C:.
Runs the advanced uninstall options on the ticked program.	Ejecuta las opciones de desinstalación avanzada en el programa marcado.
SAFE SCAN	ANÁLISIS SEGURO
SAVE THIS DRIVE	GUARDAR ESTE DISCO
SEARCHING IN	BUSCANDO EN
SELECTED SCAN	ANÁLISIS SELECCIONADO
SERIOUS PROBLEM	PROBLEMA GRAVE
SHA-256 {0}...  -  verified byte-for-byte	SHA-256 {0}...  -  comprobado byte por byte
SIGNS YOU OUT	CIERRA SUS SESIONES
SPACE TO FREE	ESPACIO A LIBERAR
SSD speed	Velocidad del SSD
START HERE	EMPIECE AQUÍ
STEP 1	PASO 1
STEP 2	PASO 2
STEP 3	PASO 3
SVG graphic	Gráfico SVG
Safe	Seguro
Safe steps plus more cleanup. Cookies stay off.	Los pasos de Seguro más otra limpieza. Las cookies se quedan fuera.
Safety	Seguridad
Safety blocked deletion outside the approved root: {0}	La seguridad bloqueó un borrado fuera de la raíz aprobada: {0}
Same SHA-256	Mismo SHA-256
Same size	Mismo tamaño
Save	Guardar
Save a Windows restore point (safety net)	Guardar un punto de restauración de Windows (red de seguridad)
Save all open work before restarting. Restart this PC now?	Guarde todo su trabajo abierto antes de reiniciar. ¿Reiniciar esta PC ahora?
Save all open work before shutting down. Shut down this PC now?	Guarde todo su trabajo abierto antes de apagar. ¿Apagar esta PC ahora?
Save the image on a drive with a letter, such as D:.	Guarde la imagen en un disco con letra, como D:.
Saved Games	Partidas guardadas
Saves a Windows restore point before anything changes, so Windows itself can go back. If Windows cannot make one, the Cleaner says so and carries on with its own backups.	Guarda un punto de restauración de Windows antes de cambiar nada, para que el propio Windows pueda volver atrás. Si Windows no puede hacer uno, el Cleaner lo dice y sigue con sus propias copias.
Saves a whole drive into one backup file that you can put back later. The drive itself is not changed.	Guarda un disco entero en un solo archivo de copia de seguridad que puede volver a poner después. El disco en sí no se cambia.
Saving the Rescue system to this PC...	Guardando el sistema de rescate en esta PC...
Scan all Windows accounts for leftovers	Buscar restos en todas las cuentas de Windows
Scan all of {0} as well. {1} free of {2}.	Analizar también todo {0}. {1} libres de {2}.
Scan complete	Análisis terminado
Scan failed: {0}	Falló el análisis: {0}
Scan for duplicates	Buscar duplicados
Scan now?	¿Analizar ahora?
Scan stopped.	Análisis detenido.
Scan:      Windows Defender {0} scan	Análisis:      análisis {0} de Windows Defender
Scanning	Analizando
Scans all accessible files. This may take several hours.	Analiza todos los archivos accesibles. Puede tardar varias horas.
Scans common threat locations without changing exclusions.	Analiza los lugares comunes de amenazas sin cambiar las exclusiones.
Scans protected Windows files and repairs damaged copies.	Analiza los archivos protegidos de Windows y repara las copias dañadas.
Scans refused in the last 30 days: {0} (quick {1}, full {2}). Last:	Análisis rechazados en los últimos 30 días: {0} (rápido {1}, completo {2}). Último:
Scheduled task "{0}" runs from an unusual place: {1}	La tarea programada "{0}" se ejecuta desde un lugar raro: {1}
Scheduled tasks (not Microsoft): none run from unusual places.	Tareas programadas (que no son de Microsoft): ninguna se ejecuta desde lugares raros.
Scroll down	Bajar
Scroll down for more tools	Baje para ver más herramientas
Scroll up	Subir
Search	Buscar
Search AI items (Copilot, Edge...)	Buscar elementos de IA (Copilot, Edge...)
Search engine used in the address bar	Motor de búsqueda que se usa en la barra de direcciones
Search for this board's drivers	Buscar los controladores de esta placa
Seconds spent (the threads overlap, so these do not add up to the total):	Segundos usados (los hilos se solapan, así que no suman el total):
Secure	Respaldo
Secure can take a long time, and if the battery runs out the image is lost. Please plug in the charger and keep the lid open until it is done.	Respaldo puede tardar mucho, y si se acaba la batería se pierde la imagen. Conecte el cargador y deje la tapa abierta hasta que termine.
Secure {0} into:	Respaldo {0} en:
Security	Seguridad
Security alert - PHP	Alerta de seguridad - PHP
Security checkup	Revisión de seguridad
See all	Ver todo
See past results	Ver resultados anteriores
See what is new and update	Ver lo nuevo y actualizar
See what the Cleaner did, open the reports, and undo changes to settings	Ver lo que hizo el Cleaner, abrir los informes y deshacer cambios de ajustes
Select cleanup items after reviewing the estimated impact. Passwords, bookmarks, personal documents, and active sessions remain protected unless cookie cleanup is explicitly selected.	Elija los elementos de limpieza después de revisar el efecto estimado. Las contraseñas, los marcadores, los documentos personales y las sesiones abiertas quedan protegidos a menos que se elija expresamente la limpieza de cookies.
Select down to...	Seleccionar hasta...
Select exactly what you want to run. Nothing starts until you review and confirm the plan.	Elija exactamente lo que quiere ejecutar. No empieza nada hasta que usted revise y confirme el plan.
Select none	No seleccionar nada
Select using checkboxes	Seleccionar con casillas
Selected tasks:	Tareas seleccionadas:
Serial number: not reported	Número de serie: no informado
Serial number: {0}	Número de serie: {0}
Serious: this needs attention now. Click to check again.	Grave: esto necesita atención ya. Haga clic para revisar otra vez.
Service	Servicio
Services not checked:	Servicios no revisados:
Setting up the stick...	Preparando la memoria...
Settings	Configuración
Settings changes can be undone.	Los cambios de ajustes se pueden deshacer.
Settings is open at Text input. Under "Customize Copilot key on keyboard", choose Copilot.	Configuración está abierta en Entrada de texto. En "Personalizar la tecla Copilot del teclado", elija Copilot.
Settings is open at Text input. Under "Customize Copilot key on keyboard", choose Search.	Configuración está abierta en Entrada de texto. En "Personalizar la tecla Copilot del teclado", elija Buscar.
Setup	Instalación
Shortcuts	Accesos directos
Shortcuts to documents you opened, not the documents	Accesos directos a los documentos que abrió, no los documentos
Show Windows updates	Mostrar las actualizaciones de Windows
Show advanced options	Mostrar opciones avanzadas
Show all tools	Ver todo
Show available updates	Mostrar las actualizaciones disponibles
Show each item	Mostrar cada elemento
Show each item - change just one thing	Mostrar cada elemento - cambiar una sola cosa
Show in folder	Mostrar en la carpeta
Show in the registry	Mostrar en el registro
Show items in groups	Mostrar los elementos en grupos
Show me	Muéstreme
Show me first	Muéstrenme primero
Show only broken programs	Mostrar solo los programas dañados
Show protected items	Mostrar los elementos protegidos
Show system components	Mostrar los componentes del sistema
Show unregistered applications	Mostrar las aplicaciones no registradas
Shows about how long a Safe, Medium and Advanced scan would take on this PC	Muestra aproximadamente cuánto tardaría un análisis Seguro, Medio y Avanzado en esta PC
Shows here after your first clean	Aparece aquí después de su primera limpieza
Shows only programs whose uninstaller is missing. Click again to show everything.	Muestra solo los programas a los que les falta el desinstalador. Haga clic otra vez para mostrarlo todo.
Shows or hides installed Windows updates in the list.	Muestra u oculta en la lista las actualizaciones de Windows instaladas.
Shows the extra buttons. Click again to hide them.	Muestra los botones extra. Haga clic otra vez para ocultarlos.
Shows the memory installed in this PC (size, type, speed), how much is in use, and whether Windows has recorded memory errors in the last 30 days. Only looks - nothing is changed.	Muestra la memoria instalada en esta PC (tamaño, tipo, velocidad), cuánta está en uso, y si Windows ha anotado errores de memoria en los últimos 30 días. Solo mira - no se cambia nada.
Shows which folders, programs and file types Defender skips, and marks any that look risky. Nothing is ever removed - exclusions you added on purpose, like a work or tools folder, always stay.	Muestra qué carpetas, programas y tipos de archivo omite Defender, y señala los que parecen peligrosos. Nunca se quita nada - las exclusiones que usted agregó a propósito, como una carpeta de trabajo o de herramientas, siempre se quedan.
Shred deleted files	Triturar los archivos borrados
Shred deleted files (SSD and NVMe)	Triturar los archivos borrados (SSD y NVMe)
Shredded for good on SSD drive(s) {0}. Deleted files there cannot be brought back.	Triturado para siempre en el/los disco(s) SSD {0}. Los archivos borrados de allí no se pueden recuperar.
Shut down my PC when it finishes	Apagar mi PC cuando termine
Shut down my PC when it finishes (60 seconds, you can cancel)	Apagar mi PC cuando termine (60 segundos, puede cancelar)
Shut down now	Apagar ahora
Shut down when done	Apagar al terminar
Shutting down…	Apagando…
Sign in to the browser first.	Inicie sesión primero en el navegador.
Signed in	Sesión iniciada
Size	Tamaño
Size: {0}  (nothing is missing - Windows counts in 1,024s, so it shows {1} GB)	Tamaño: {0}  (no falta nada - Windows cuenta de 1024 en 1024, así que muestra {1} GB)
Skip	Omitir
Skipped - Windows or program file, not safe to remove	Omitido - archivo de Windows o de programa, no es seguro quitarlo
Skipped a registry entry:	Se omitió una entrada del registro:
Skipped {0}: close it and run this again.	Se omitió {0}: ciérrelo y vuelva a ejecutar esto.
Skipped: Microsoft Defender does not run in Safe Mode. Restart Windows normally to scan.	Omitido: Microsoft Defender no funciona en Modo seguro. Reinicie Windows de forma normal para analizar.
Skipped: Notepad is open. Close Notepad and run this again.	Omitido: el Bloc de notas está abierto. Cierre el Bloc de notas y vuelva a ejecutar esto.
Skipped: Windows cannot make a restore point in Safe Mode. Restart Windows normally to make one.	Omitido: Windows no puede hacer un punto de restauración en Modo seguro. Reinicie Windows de forma normal para hacer uno.
Slowest part:	Parte más lenta:
Smallest file  -  slower	Archivo más pequeño  -  más lento
Smart App Control	Control inteligente de aplicaciones
SmartCopy	Copia inteligente
SmartCopy, Secure, Restore and Rescue USB: copy or back up a whole drive	Copia inteligente, Respaldo, Restaurar y USB de rescate: copiar o guardar un disco entero
So if a PC still crawls after a clean, it is nobody's fault. It may simply be ready to retire to a quiet life on a shelf, with a gold watch and a farewell cake. Give it a good send-off, and when the new one arrives, I will keep that one running nicely too.	Así que si una PC sigue lentísima después de una limpieza, no es culpa de nadie. Puede que simplemente esté lista para jubilarse a una vida tranquila en un estante, con un reloj de oro y un pastel de despedida. Despídala como se merece, y cuando llegue la nueva, también la mantendré funcionando bien.
Software	Software
Some apps could not be removed:	Algunas aplicaciones no se pudieron quitar:
Some apps may close or restart during their update. Save your work first.	Algunas aplicaciones pueden cerrarse o reiniciarse durante su actualización. Guarde primero su trabajo.
Some damaged Windows system files could not be repaired. Run "DISM RestoreHealth", restart, then run System File Checker again.	Algunos archivos de sistema de Windows dañados no se pudieron reparar. Ejecute "DISM RestoreHealth", reinicie y vuelva a ejecutar el Comprobador de archivos de sistema.
Some damaged Windows system files were found and repaired. Restart the PC to finish.	Se encontraron y repararon algunos archivos de sistema de Windows dañados. Reinicie la PC para terminar.
Some items open Gmail, Word, Edge, Settings, the Microsoft Store or a download page at the right place. The last click there is yours - the steps show when it runs.	Algunos elementos abren Gmail, Word, Edge, Configuración, Microsoft Store o una página de descarga en el lugar correcto. El último clic allí es suyo - los pasos aparecen cuando se ejecuta.
Some of it could not be removed:	Una parte no se pudo quitar:
Something is already running.	Ya hay algo en marcha.
Something went wrong:	Algo salió mal:
Sony RAW photo	Foto RAW de Sony
Sorry, this PC is not strong enough to run 2 at the same time right now.{0}{1}Please wait until {2} is finished and closed.	Lo siento, esta PC no tiene fuerza suficiente para ejecutar 2 a la vez ahora mismo.{0}{1}Espere a que {2} termine y se cierre.
Sorry, this PC is not strong enough to run all 3 at the same time.{0}{1}Try 2. If that does not work, do one at a time, that will work.	Lo siento, esta PC no tiene fuerza suficiente para ejecutar los 3 a la vez.{0}{1}Pruebe con 2. Si eso no funciona, haga uno por uno, así sí funcionará.
Sound	Sonido
Sound device	Dispositivo de sonido
Sounds: a soft chime when a clean finishes, and a small tick when you point at a button	Sonidos: un timbre suave cuando termina una limpieza, y un clic pequeño cuando señala un botón
Source	Origen
Space	Espacio
Space is low. Run the Cleanup tasks and the large files list.	Queda poco espacio. Ejecute las tareas de Limpieza y la lista de archivos grandes.
Speed	Velocidad
Speed and space	Velocidad y espacio
Speed test: about {0} MB/s writing ({1}).	Prueba de velocidad: unos {0} MB/s escribiendo ({1}).
Speed test: not possible on {0}: (full, locked or read-only).	Prueba de velocidad: no es posible en {0}: (lleno, bloqueado o de solo lectura).
Speed test: this drive has no drive letter, so it was skipped.	Prueba de velocidad: este disco no tiene letra, así que se omitió.
Spyware and adware sweep	Revisión de programas espía y de publicidad
Start anyway?	¿Iniciar de todos modos?
Start now?	¿Iniciar ahora?
Start?	¿Iniciar?
Started	Iniciado
Started the {0} paused startup program(s) again.	Se volvieron a iniciar los {0} programa(s) de inicio pausados.
Starting the Windows 11 Setup Wizard. Click "Accept and install" in its window.	Iniciando el Asistente de instalación de Windows 11. Haga clic en "Aceptar e instalar" en su ventana.
Starting the system file check…	Iniciando la revisión de archivos de sistema…
Starting {0}…	Iniciando {0}…
Starts with Windows from an unusual place: {0}  ({1})	Se inicia con Windows desde un lugar raro: {0}  ({1})
Startup	Inicio
Startup apps	Aplicaciones de inicio
Startup programs: all start from normal places.	Programas de inicio: todos se inician desde lugares normales.
Status	Estado
Steam and Epic web caches; launchers rebuild them	Cachés web de Steam y Epic; los lanzadores las vuelven a crear
Step 1 of 3: recording what is on your PC now.	Paso 1 de 3: anotando lo que hay ahora en su PC.
Step 3 of 3: checking what the installer added.	Paso 3 de 3: revisando lo que agregó el instalador.
Stop	Detener
Stop / allow Wand pop-ups	Detener / permitir las ventanas emergentes de Wand
Stop after current task	Detener después de la tarea actual
Stop it and close the Duplicate Finder? (No = keep it running in the background)	¿Detenerlo y cerrar el Duplicate Finder? (No = dejarlo funcionando en segundo plano)
Stop now?	¿Detener ahora?
Stop now? The target drive will be left only partly written.	¿Detener ahora? El disco de destino quedará escrito solo en parte.
Stop sending typing data	Dejar de enviar datos de escritura
Stop sending typing data to Microsoft	Dejar de enviar datos de escritura a Microsoft
Stop starting with Windows	Dejar de iniciar con Windows
Stop waiting for this one	Dejar de esperar a este
Stopped	Detenido
Stopped: {0}	Detenido: {0}
Stopping after current task…	Deteniendo después de la tarea actual…
Stopping the current operation. Windows will tidy up after it; the scan can be run again at any time.	Deteniendo la operación actual. Windows pondrá todo en orden después; el análisis se puede volver a ejecutar cuando quiera.
Stops the Start menu search box from sending what you type to Bing and showing web and AI results. Searching your own files and apps still works. Takes effect after you sign out and back in.	Impide que el cuadro de búsqueda del menú Inicio envíe a Bing lo que usted escribe y muestre resultados web y de IA. Buscar sus propios archivos y aplicaciones sigue funcionando. Se aplica después de cerrar sesión y volver a entrar.
Store cache only; apps and purchases are kept	Solo la caché de la Tienda; se conservan las aplicaciones y las compras
Success	Éxito
Summary	Resumen
Switch On or Off AI	Activar o desactivar la IA
Switch between the simple view and every tool	Cambiar entre la vista sencilla y todas las herramientas
Switch off AI	Desactivar la IA
Switch off AI in Windows and web browsers	Desactivar la IA en Windows y en los navegadores
Switch to the DRDirect Cleaner. Use its Remove programs button to come back here.	Pasar al DRDirect Cleaner. Use su botón Quitar programas para volver aquí.
Switched on and off {0} times.	Encendido y apagado {0} veces.
Switched on and off: this drive does not report how many times.	Encendido y apagado: este disco no informa cuántas veces.
Switches "SdbinstMergeDbTask" back on, exactly as Windows has it by default. Does nothing if it is already on.	Vuelve a activar "SdbinstMergeDbTask", exactamente como lo tiene Windows por defecto. No hace nada si ya está activado.
Switches Hibernate and Fast Startup back on. Needs free space on C: about the size of your memory. If there is not enough room, the Cleaner leaves it off and tells you to use Sleep instead.	Vuelve a activar la Hibernación y el Inicio rápido. Necesita espacio libre en C: más o menos del tamaño de su memoria. Si no hay espacio suficiente, el Cleaner lo deja desactivado y le dice que use la Suspensión.
Switches off "SdbinstMergeDbTask", a Windows task that only helps very old programs run. Some PCs protect it; if so, the Cleaner tells you and leaves it alone. Nothing is deleted, and "Turn the compatibility task back on" undoes it.	Desactiva "SdbinstMergeDbTask", una tarea de Windows que solo ayuda a funcionar a programas muy viejos. Algunas PC la protegen; si es así, el Cleaner se lo dice y la deja como está. No se borra nada, y "Volver a activar la tarea de compatibilidad" lo deshace.
Switches off Recall (the snapshots of your screen), Click to Do, and the AI tools in Paint and Notepad. Takes effect after the restart. "Turn back on" undoes it.	Desactiva Recall (las capturas de su pantalla), Click to Do y las herramientas de IA de Paint y el Bloc de notas. Se aplica después de reiniciar. "Volver a activar" lo deshace.
Switches the Windows firewall, Microsoft Defender real-time protection and Windows Update back on if any of them are off. When another antivirus or firewall is in charge, that part is left alone.	Vuelve a activar el firewall de Windows, la protección en tiempo real de Microsoft Defender y Windows Update si alguno está desactivado. Cuando otro antivirus o firewall está a cargo, esa parte se deja como está.
Sync	Sincronizar
System	Sistema
System File Checker	Comprobador de archivos de sistema
System File Checker could not start the Windows Modules Installer service. Restart the PC and run it again.	El Comprobador de archivos de sistema no pudo iniciar el servicio Instalador de módulos de Windows. Reinicie la PC y vuelva a ejecutarlo.
System File Checker did not report a result. It was most likely stopped before it finished.	El Comprobador de archivos de sistema no dio ningún resultado. Lo más probable es que se detuviera antes de terminar.
System File Checker finished with exit code {0}.	El Comprobador de archivos de sistema terminó con el código de salida {0}.
System File Checker finished.	El Comprobador de archivos de sistema terminó.
System File Checker made no progress{0} for {1} minutes, so the Cleaner stopped waiting for it. Windows was most likely busy installing an update. Restart the PC and run it again.	El Comprobador de archivos de sistema no avanzó{0} durante {1} minutos, así que el Cleaner dejó de esperarlo. Lo más probable es que Windows estuviera ocupado instalando una actualización. Reinicie la PC y vuelva a ejecutarlo.
System File Checker {0}, so the Cleaner stopped it. Windows is most likely busy installing an update. Let Windows Update finish (Settings > Windows Update), restart the PC, then run System File Checker again. Nothing was changed.	El Comprobador de archivos de sistema {0}, así que el Cleaner lo detuvo. Lo más probable es que Windows esté ocupado instalando una actualización. Deje que Windows Update termine (Configuración > Windows Update), reinicie la PC y vuelva a ejecutar el Comprobador de archivos de sistema. No se cambió nada.
System error memory dump files	Archivos de volcado de memoria de errores del sistema
System error minidump files	Archivos de minivolcado de errores del sistema
TCP heuristics before reset:	Heurística de TCP antes del restablecimiento:
TEST MODE is active. External Windows operations are simulated and file deletion is limited to the supplied test folder.	El MODO DE PRUEBA está activo. Las operaciones externas de Windows se simulan y el borrado de archivos se limita a la carpeta de prueba indicada.
TEST MODE: nothing was changed.	MODO DE PRUEBA: no se cambió nada.
TEST MODE: nothing was opened.	MODO DE PRUEBA: no se abrió nada.
TEST MODE: nothing was uninstalled.	MODO DE PRUEBA: no se desinstaló nada.
TEST MODE: restart was not performed.	MODO DE PRUEBA: no se hizo el reinicio.
TEST MODE: the automatic restart was not performed.	MODO DE PRUEBA: no se hizo el reinicio automático.
TEST MODE: would run {0} {1}	MODO DE PRUEBA: se ejecutaría {0} {1}
TEST MODE: {0} settings were not changed.	MODO DE PRUEBA: los ajustes de {0} no se cambiaron.
TEST MODE: {0} was not changed.	MODO DE PRUEBA: {0} no se cambió.
THIS PC	ESTA PC
TIFF image	Imagen TIFF
TO PREVENT LOSING DATA, YOU NEED TO CLEAN SOME SPACE OUT OF {0}: NOW. Click	PARA NO PERDER DATOS, TIENE QUE LIBERAR ESPACIO EN {0}: YA. Haga clic
TOTAL SETS: {0}	GRUPOS EN TOTAL: {0}
TOTAL THIS SESSION	TOTAL DE ESTA SESIÓN
TRIAL - 1 DAY LEFT	PRUEBA - QUEDA 1 DÍA
TRIAL - {0} DAYS LEFT	PRUEBA - QUEDAN {0} DÍAS
TRIAL ENDS TODAY	LA PRUEBA TERMINA HOY
Take "{0}" off the list of installed programs, without running its uninstaller?	¿Quitar "{0}" de la lista de programas instalados, sin ejecutar su desinstalador?
Takes a few seconds. Nothing is changed.	Tarda unos segundos. No se cambia nada.
Takes out only the AI websites the Cleaner blocked.	Quita solo los sitios web de IA que el Cleaner bloqueó.
Taskbar jump lists and Recent Items	Listas de accesos directos de la barra de tareas y Elementos recientes
Telemetry settings are back to how they were before the Cleaner changed them. Restart Windows so the services start again.	Los ajustes de telemetría volvieron a como estaban antes de que el Cleaner los cambiara. Reinicie Windows para que los servicios se vuelvan a iniciar.
Temperature	Temperatura
Temperature, life left and error counts are not available for this drive (some USB and RAID drives do not report them).	La temperatura, la vida restante y los conteos de errores no están disponibles para este disco (algunos discos USB y RAID no los informan).
Temporary cache only; logins and chats are kept	Solo la caché temporal; se conservan los inicios de sesión y los chats
Test mode: the DRDirect Uninstaller Program would open here.	Modo de prueba: aquí se abriría el programa DRDirect Uninstaller.
Test version of the new DRDirect Uninstaller.	Versión de prueba del nuevo DRDirect Uninstaller.
Text file	Archivo de texto
Text file (*.txt)|*.txt	Archivo de texto (*.txt)|*.txt
That ISO has no Windows image in it.	Esa ISO no tiene ninguna imagen de Windows dentro.
That ISO is not a Windows install ISO.	Esa ISO no es una ISO de instalación de Windows.
That ISO is not for 64-bit Intel and AMD PCs.	Esa ISO no es para PC Intel y AMD de 64 bits.
That ISO is {0}, but this PC has {1}. Use a {2} ISO.	Esa ISO es {0}, pero esta PC tiene {1}. Use una ISO de {2}.
That code is not correct for this PC. Check it and try again.	Ese código no es correcto para esta PC. Revíselo y vuelva a intentarlo.
That drive is no longer there.	Ese disco ya no está.
That file is no longer there.	Ese archivo ya no está.
That file or folder was not found.	No se encontró ese archivo o carpeta.
That folder does not exist:	Esa carpeta no existe:
That is a Windows or system folder. It is never removed.	Esa es una carpeta de Windows o del sistema. Nunca se quita.
That is a lot of startup programs and can slow sign-in. Turn the ones you do not need off in Windows Settings > Apps > Startup. Nothing was changed.	Son muchos programas de inicio y pueden hacer lento el inicio de sesión. Desactive los que no necesite en Configuración de Windows > Aplicaciones > Inicio. No se cambió nada.
That is the Windows drive. Nothing was changed.	Ese es el disco de Windows. No se cambió nada.
That key is not correct for this PC. Check it and try again.	Esa clave no es correcta para esta PC. Revísela y vuelva a intentarlo.
That password is not right.	Esa contraseña no es correcta.
The AI Assistant is now off in Adobe Acrobat and Reader. Close Acrobat completely and open it again. Acrobat may say some settings are managed by your organization - that is what keeps the AI off. "Turn back on" removes it.	El Asistente de IA ya está desactivado en Adobe Acrobat y Reader. Cierre Acrobat por completo y vuelva a abrirlo. Acrobat puede decir que algunos ajustes los administra su organización - eso es lo que mantiene la IA desactivada. "Volver a activar" lo quita.
The AI apps you picked will be uninstalled. They can be installed again from the Microsoft Store.	Las aplicaciones de IA que eligió se desinstalarán. Se pueden volver a instalar desde Microsoft Store.
The AI model {0} downloaded could not be fully deleted, probably because {0} is open. Close {0} completely, then run this again.	El modelo de IA que descargó {0} no se pudo borrar por completo, probablemente porque {0} está abierto. Cierre {0} por completo y vuelva a ejecutar esto.
The Advanced scan is set to shut this PC down when it finishes, after a 60 second countdown you can cancel. Pick another choice below if you do not want that.	El análisis Avanzado está configurado para apagar esta PC cuando termine, después de una cuenta atrás de 60 segundos que puede cancelar. Elija otra opción abajo si no quiere eso.
The ChatGPT app	La aplicación de ChatGPT
The Claude app	La aplicación de Claude
The Claude website is now blocked in {0}. Close and reopen the browser. The Claude app was never touched, and "Turn back on" opens the website again.	El sitio web de Claude ya está bloqueado en {0}. Cierre y vuelva a abrir el navegador. La aplicación de Claude nunca se tocó, y "Volver a activar" abre otra vez el sitio web.
The Claude website is open again in {0}. Close and reopen the browser. The Claude app was never touched.	El sitio web de Claude está abierto otra vez en {0}. Cierre y vuelva a abrir el navegador. La aplicación de Claude nunca se tocó.
The Claude website was not blocked by the Cleaner, so there was nothing to put back.	El Cleaner no había bloqueado el sitio web de Claude, así que no había nada que volver a poner.
The Cleaner never removes exclusions. Yours stay exactly as they are.	El Cleaner nunca quita exclusiones. Las suyas se quedan exactamente como están.
The Copilot app	La aplicación de Copilot
The DRDirect Cleaner is not open, and this window does not know where it is kept.	El DRDirect Cleaner no está abierto, y esta ventana no sabe dónde está guardado.
The DRDirect Cleaner is not open. Open it from its shortcut.	El DRDirect Cleaner no está abierto. Ábralo desde su acceso directo.
The DRDirect Uninstaller Program was not found beside the Cleaner.	No se encontró el programa DRDirect Uninstaller junto al Cleaner.
The DRDirect Uninstaller could not start:	El DRDirect Uninstaller no pudo iniciarse:
The DRDirect Uninstaller needs a key.	El DRDirect Uninstaller necesita una clave.
The DRDirect folder is not where it should be, so nothing was removed.	La carpeta DRDirect no está donde debería, así que no se quitó nada.
The Duplicate Finder is not included with this licence, and is not installed on this PC.	El Duplicate Finder no está incluido con esta licencia, y no está instalado en esta PC.
The Duplicate Finder is not included with this licence.	El Duplicate Finder no está incluido con esta licencia.
The Duplicate Finder is not included with this licence. Contact DRDirect for a code.	El Duplicate Finder no está incluido con esta licencia. Pida un código a DRDirect.
The Duplicate Finder is not included with this licence. Contact DRDirect to buy it.	El Duplicate Finder no está incluido con esta licencia. Contacte a DRDirect para comprarlo.
The Microsoft 365 Copilot app	La aplicación Microsoft 365 Copilot
The PC could not be restarted from here: {0}	No se pudo reiniciar la PC desde aquí: {0}
The PC is kept awake until it is done. On a laptop, keep the lid open.{0}	La PC se mantiene despierta hasta que termine. En una laptop, deje la tapa abierta.{0}
The Rescue USB app could not be downloaded right now, so the USB was not touched.	No se pudo descargar ahora la aplicación de la USB de rescate, así que no se tocó la USB.
The Rescue USB has no start-up menu to add Windows to.	La USB de rescate no tiene menú de inicio al que agregar Windows.
The Rescue USB is ready on drive {0}.	La USB de rescate está lista en el disco {0}.
The Rescue USB is ready. (Test mode: nothing was written.)	La USB de rescate está lista. (Modo de prueba: no se escribió nada.)
The Rescue app file '{0}' is missing on this PC. Check for updates in the Cleaner, then try again. Nothing was changed on the USB.	Falta en esta PC el archivo de la aplicación de rescate '{0}'. Busque actualizaciones en el Cleaner y vuelva a intentarlo. No se cambió nada en la USB.
The Rescue part works as usual.	La parte de rescate funciona como siempre.
The Rescue system could not be saved from the USB (robocopy code {0}). Nothing was changed.	No se pudo guardar el sistema de rescate desde la USB (código de robocopy {0}). No se cambió nada.
The Rescue system on the USB is not complete. Nothing was changed.	El sistema de rescate de la USB no está completo. No se cambió nada.
The USB holds {0} file(s), about {1}. Copy anything you want to keep first.	La USB tiene {0} archivo(s), unos {1}. Copie primero lo que quiera conservar.
The USB is erased and formatted. Everything on it now will be deleted.{0}	La USB se borra y se formatea. Todo lo que tiene ahora se borrará.{0}
The Windows ISO file was not found.	No se encontró el archivo ISO de Windows.
The Windows component store is healthy. Nothing needed repairing.	El almacén de componentes de Windows está sano. No hacía falta reparar nada.
The Windows firewall	El firewall de Windows
The Windows memory test has not been run on this PC yet (it is in Fix Windows). Only that test can prove RAM is fault-free.	Todavía no se ha hecho la prueba de memoria de Windows en esta PC (está en Arreglar Windows). Solo esa prueba puede demostrar que la RAM no tiene fallas.
The Windows memory test is open. Choose "Restart now" or "Check for problems the next time I start my computer". Save your work first. The result appears after Windows starts again.	La prueba de memoria de Windows está abierta. Elija "Reiniciar ahora" o "Buscar problemas la próxima vez que inicie mi computadora". Guarde primero su trabajo. El resultado aparece cuando Windows arranca otra vez.
The activation window could not be found in this copy. Contact DRDirect.	No se encontró la ventana de activación en esta copia. Contacte a DRDirect.
The app	La aplicación
The backup file is complete and not damaged.	El archivo de copia de seguridad está completo y no está dañado.
The backup has no partitions.	La copia de seguridad no tiene particiones.
The backup may not fit on {0}: (about {1} needed, {2} free). Free some space or plug in a bigger drive.	Puede que la copia de seguridad no quepa en {0}: (hacen falta unos {1}, hay {2} libres). Libere espacio o conecte un disco más grande.
The browsers you picked will show "Managed by your organization" - that is what keeps their AI off. "Turn back on" removes it.	Los navegadores que eligió mostrarán "Administrado por su organización" - eso es lo que mantiene su IA desactivada. "Volver a activar" lo quita.
The check could not finish: {0}	La revisión no pudo terminar: {0}
The check failed: {0} is missing on the USB.	Falló la revisión: falta {0} en la USB.
The compatibility task is already off. Nothing was changed.	La tarea de compatibilidad ya está desactivada. No se cambió nada.
The compatibility task is already on. Nothing was changed.	La tarea de compatibilidad ya está activada. No se cambió nada.
The compatibility task is now {0}.	La tarea de compatibilidad ahora está {0}.
The countdown has finished. Windows is restarting now.	Terminó la cuenta atrás. Windows se está reiniciando ahora.
The countdown has finished. Windows is shutting down now.	Terminó la cuenta atrás. Windows se está apagando ahora.
The data does not fit. {0} holds {1} of data (plus {2} in the other partitions), and the target only has room for {3} on {0}. Use a bigger target drive.	Los datos no caben. {0} tiene {1} de datos (más {2} en las otras particiones), y el destino solo tiene espacio para {3} en {0}. Use un disco de destino más grande.
The download was not complete or was changed on the way. Nothing was changed on the USB. Please try again.	La descarga no se completó o se cambió por el camino. No se cambió nada en la USB. Vuelva a intentarlo.
The downloaded file is not signed by Microsoft.	El archivo descargado no está firmado por Microsoft.
The downloaded file was not signed by Microsoft, so it was deleted and NOT opened.	El archivo descargado no estaba firmado por Microsoft, así que se borró y NO se abrió.
The drive being copied is the slowest part.	El disco que se está copiando es la parte más lenta.
The drive has been copied.	El disco se copió.
The drive has been restored.	El disco se restauró.
The drive is smaller than the one the backup came from, and the backup fits: it is put back, and the main partition is then grown to fill the drive.	El disco es más pequeño que el de donde salió la copia de seguridad, y la copia cabe: se vuelve a poner, y después la partición principal se agranda hasta llenar el disco.
The drive or image ended earlier than expected.	El disco o la imagen se acabó antes de lo esperado.
The drive the image is saved on is the slowest part.	El disco donde se guarda la imagen es la parte más lenta.
The embedded maintenance engine could not be located beside the application.	No se encontró el motor de mantenimiento incluido junto a la aplicación.
The fast engine could not be prepared for the Rescue system. Nothing was changed on the USB.	No se pudo preparar el motor rápido para el sistema de rescate. No se cambió nada en la USB.
The file name must end in .drimg	El nombre del archivo tiene que terminar en .drimg
The firewall is off	El firewall está desactivado
The free try covers the Safe scan. Contact DRDirect for a code to unlock the rest.	La prueba gratis cubre el análisis Seguro. Pida a DRDirect un código para desbloquear el resto.
The full sweep. Cookies are never ticked, so nobody gets signed out.	La limpieza completa. Las cookies nunca se marcan, así que a nadie se le cierra la sesión.
The hibernation file; Hibernate and Fast Startup stop until turned back on	El archivo de hibernación; la Hibernación y el Inicio rápido se detienen hasta que se vuelvan a activar
The image cannot be saved on the drive you are copying. Choose a different drive.	La imagen no se puede guardar en el disco que está copiando. Elija otro disco.
The image file is cut short.	El archivo de imagen está incompleto.
The image file is damaged (bad block at	El archivo de imagen está dañado (bloque dañado en
The image file is damaged (bad block at 0).	El archivo de imagen está dañado (bloque dañado en 0).
The image file is damaged (checksum does not match).	El archivo de imagen está dañado (la suma de comprobación no coincide).
The image file is damaged (size does not match).	El archivo de imagen está dañado (el tamaño no coincide).
The image file is damaged.	El archivo de imagen está dañado.
The image file is stored on the drive you are restoring to. Copy it to another drive first.	El archivo de imagen está guardado en el disco que está restaurando. Cópielo primero a otro disco.
The installer has finished	El instalador terminó
The job is still running. Press Stop first, or wait until it is done.	El trabajo todavía está en marcha. Presione Detener primero, o espere a que termine.
The last Windows memory test ({0}) found no errors.	La última prueba de memoria de Windows ({0}) no encontró errores.
The last Windows memory test ({0}) reported a problem. Replace or reseat the RAM, and back up anything important.	La última prueba de memoria de Windows ({0}) informó de un problema. Cambie o vuelva a colocar la RAM, y haga copia de todo lo importante.
The maintenance task ended without a final status.	La tarea de mantenimiento terminó sin un estado final.
The memory check only looks. The Windows memory test needs a restart that Windows asks about, and this app never restarts the PC by itself.	La revisión de memoria solo mira. La prueba de memoria de Windows necesita un reinicio que Windows pregunta, y esta aplicación nunca reinicia la PC por su cuenta.
The name is too short to search for safely. Type the program's full name.	El nombre es demasiado corto para buscarlo con seguridad. Escriba el nombre completo del programa.
The name of the program you are installing:	El nombre del programa que está instalando:
The official {0} download page is open in the web browser. Download it and run the installer.	La página oficial de descarga de {0} está abierta en el navegador. Descárguelo y ejecute el instalador.
The official {0} download page is open in the web browser. Download the app and run the installer.	La página oficial de descarga de {0} está abierta en el navegador. Descargue la aplicación y ejecute el instalador.
The operation had already moved on. It will stop at the end of this task.	La operación ya había seguido adelante. Se detendrá al final de esta tarea.
The partition table is not normal.	La tabla de particiones no es normal.
The previous Windows installation used {0}; about {1} was freed.	La instalación anterior de Windows ocupaba {0}; se liberaron unos {1}.
The processor is the slowest part (compressing and locking the data).	El procesador es la parte más lenta (comprimir y bloquear los datos).
The program "{0}" crashed or froze {1} times in the last 30 days.	El programa "{0}" se cerró solo o se congeló {1} veces en los últimos 30 días.
The rescue file is missing. Nothing was changed.	Falta el archivo de rescate. No se cambió nada.
The result is shown below. Nothing was changed on this PC.	El resultado aparece abajo. No se cambió nada en esta PC.
The safest steps only.	Solo los pasos más seguros.
The scan was overdue. The Cleaner asked to run it and the customer chose not to. Nothing was scanned.	El análisis estaba atrasado. El Cleaner pidió ejecutarlo y el cliente decidió no hacerlo. No se analizó nada.
The scan will pause when the step running now has finished. Press the button again to carry on without pausing.	El análisis hará una pausa cuando termine el paso que se está ejecutando ahora. Presione otra vez el botón para seguir sin pausa.
The source drive ended earlier than expected.	El disco de origen se acabó antes de lo esperado.
The source drive has no partitions.	El disco de origen no tiene particiones.
The source drive's partition table is not normal.	La tabla de particiones del disco de origen no es normal.
The target drive stopped accepting data.	El disco de destino dejó de aceptar datos.
The target drive was only partly written. Run it again before using that drive.	El disco de destino quedó escrito solo en parte. Vuelva a ejecutarlo antes de usar ese disco.
The target is smaller, and the data fits: only the data is copied ({0} of {1}). {2} is made smaller to fit for the copy, then put back to its full size.	El destino es más pequeño, y los datos caben: solo se copian los datos ({0} de {1}). {2} se hace más pequeño para la copia y después vuelve a su tamaño completo.
The target is too small. The source is {0} and the target is {1}.	El destino es demasiado pequeño. El origen tiene {0} y el destino {1}.
The taskbar did not come back by itself. Press Ctrl+Shift+Esc, choose Run new task, type explorer and press Enter.	La barra de tareas no volvió sola. Presione Ctrl+Mayús+Esc, elija Ejecutar nueva tarea, escriba explorer y presione Enter.
The two drives use different sector sizes, so the copy cannot be made smaller. Use a target as big as the source.	Los dos discos usan tamaños de sector distintos, así que la copia no se puede hacer más pequeña. Use un destino tan grande como el origen.
The update contained no files this version can use.	La actualización no tenía archivos que esta versión pueda usar.
The update could not be installed: {0}	No se pudo instalar la actualización: {0}
The update did not finish. Nothing was changed.	La actualización no terminó. No se cambió nada.
The update server returned something unreadable. Nothing was changed.	El servidor de actualizaciones devolvió algo que no se puede leer. No se cambió nada.
The update was not signed by DRDirect and was refused.	La actualización no estaba firmada por DRDirect y se rechazó.
The updates could not be downloaded. Check that the internet is on.	No se pudieron descargar las actualizaciones. Compruebe que Internet esté funcionando.
The window closed unexpectedly: {0}	La ventana se cerró de forma inesperada: {0}
The {0} biggest file(s) in your folders:	Los {0} archivo(s) más grandes de sus carpetas:
The {0} needs a key	{0} necesita una clave
The {0} service could not be switched off: {1}	No se pudo desactivar el servicio {0}: {1}
The {0} start-up menu of the Rescue USB is not the usual one.	El menú de inicio de {0} de la USB de rescate no es el habitual.
Then, if this PC ever will not start, the same USB can run Windows Startup Repair or reinstall {0}.	Así, si esta PC alguna vez no arranca, la misma USB puede ejecutar la Reparación de inicio de Windows o reinstalar {0}.
There are more tools here	Aquí hay más herramientas
There are no exclusions. Defender scans everything.	No hay exclusiones. Defender lo analiza todo.
There are no reports to delete.	No hay informes que borrar.
There is a new update	Hay una nueva actualización
There is no AI app or browser here that can be uninstalled.	Aquí no hay ninguna aplicación de IA ni navegador que se pueda desinstalar.
There is no other drive to save the backup on. Plug in an external drive (USB), then come back to Secure.	No hay otro disco donde guardar la copia de seguridad. Conecte un disco externo (USB) y vuelva a Respaldo.
There is no previous Windows installation on this PC (Windows.old). Nothing was changed.	No hay ninguna instalación anterior de Windows en esta PC (Windows.old). No se cambió nada.
There is nothing to undo. A removal can only be undone for {0} hours.	No hay nada que deshacer. Una desinstalación solo se puede deshacer durante {0} horas.
There was nothing to put back: the Cleaner has not changed any AI settings on this PC.	No había nada que volver a poner: el Cleaner no ha cambiado ningún ajuste de IA en esta PC.
There was nothing to restore: the Cleaner has not changed the Windows 11 ads and suggestions on this PC.	No había nada que restaurar: el Cleaner no ha cambiado los anuncios y sugerencias de Windows 11 en esta PC.
There was nothing to restore: the Cleaner has not changed the typing settings on this PC.	No había nada que restaurar: el Cleaner no ha cambiado los ajustes de escritura en esta PC.
There was nothing to restore: the Cleaner has not turned off telemetry on this PC.	No había nada que restaurar: el Cleaner no ha desactivado la telemetría en esta PC.
There were no old Windows Update backup folders on this PC.	No había carpetas viejas de copias de Windows Update en esta PC.
There were no older restore points to remove.	No había puntos de restauración más viejos que quitar.
These are only listed. Nothing was changed or deleted - check each one yourself before removing it.	Solo se muestran. No se cambió ni se borró nada - revise cada uno usted mismo antes de quitarlo.
These checks only look at the PC and show what is using space or slowing it down. Nothing is changed or deleted.	Estas revisiones solo miran la PC y muestran qué está usando espacio o poniéndola lenta. No se cambia ni se borra nada.
These could let a virus hide. If you did not add them, remove them in Windows Security > Virus & threat protection > Manage settings > Exclusions:	Esto podría dejar que un virus se esconda. Si usted no las agregó, quítelas en Seguridad de Windows > Protección antivirus y contra amenazas > Administrar la configuración > Exclusiones:
These problems should be checked by a technician.	Un técnico debería revisar estos problemas.
These programs are still running from the files being removed:	Estos programas todavía están funcionando desde los archivos que se van a quitar:
These {0} files will be moved to the Recycle Bin:	Estos {0} archivos se moverán a la Papelera de reciclaje:
They go to the Recycle Bin, so you can restore any of them.	Van a la Papelera de reciclaje, así que puede restaurar cualquiera de ellos.
This PC	Esta PC
This PC does not have the Rescue system yet. Clone & Backup makes it first, from Microsoft's free Windows ADK and Windows PE add-on (downloaded from Microsoft, needs the internet), then erases and formats the USB and makes the Rescue USB.	Esta PC todavía no tiene el sistema de rescate. Clonar y respaldar lo hace primero, con el Windows ADK y el complemento Windows PE gratis de Microsoft (descargados desde Microsoft, necesita Internet), después borra y formatea la USB y hace la USB de rescate.
This PC does not report any usable ID, so images cannot be locked to it.	Esta PC no informa ningún identificador que se pueda usar, así que las imágenes no se pueden bloquear a ella.
This PC is activated. Everything is unlocked.	Esta PC está activada. Todo está desbloqueado.
This PC runs Windows 11 version {0}. Microsoft stopped sending security updates for this version on {1}, so Windows Update can get stuck on old updates.	Esta PC tiene Windows 11 versión {0}. Microsoft dejó de enviar actualizaciones de seguridad para esta versión el {1}, así que Windows Update puede quedarse trabado en actualizaciones viejas.
This backup cannot be put on a smaller drive: {0} Use a drive as big as the one it was made from.	Esta copia de seguridad no se puede poner en un disco más pequeño: {0} Use un disco tan grande como aquel de donde salió.
This backup does not fit on this drive. Its biggest partition is {0} and the drive is {1}. Make the backup again with Secure and answer Yes to "fit a smaller drive", or use a bigger drive.	Esta copia de seguridad no cabe en este disco. Su partición más grande tiene {0} y el disco {1}. Vuelva a hacer la copia con Respaldo y conteste Sí a "caber en un disco más pequeño", o use un disco más grande.
This backup was made by an older version and cannot be put on a smaller drive.	Esta copia de seguridad la hizo una versión más vieja y no se puede poner en un disco más pequeño.
This battery does not tell Windows how worn it is.	Esta batería no le dice a Windows cuánto desgaste tiene.
This can take a few minutes. Please wait...	Esto puede tardar unos minutos. Espere por favor...
This copy cannot be activated here. Contact DRDirect.	Esta copia no se puede activar aquí. Contacte a DRDirect.
This copy has reached the end of its licence	Esta copia llegó al final de su licencia
This copy is activated. Enter a new code here to extend it.	Esta copia está activada. Escriba aquí un código nuevo para extenderla.
This copy is activated. Nothing to do.	Esta copia está activada. No hay nada que hacer.
This copy is not activated for this PC	Esta copia no está activada para esta PC
This copy of DRDirect PC Cleaner has been blocked. Please contact your software provider.	Esta copia de DRDirect PC Cleaner fue bloqueada. Contacte a su proveedor del programa.
This copy of DRDirect PC Cleaner needs attention. Please contact your software provider.	Esta copia de DRDirect PC Cleaner necesita atención. Contacte a su proveedor del programa.
This copy of the Duplicate Finder is not activated for this PC.	Esta copia del Duplicate Finder no está activada para esta PC.
This deletes the settings, reports, licence and the program file itself.	Esto borra los ajustes, los informes, la licencia y el propio archivo del programa.
This drive did not report a health status. That is normal for some external drives.	Este disco no informó ningún estado de salud. Es normal en algunos discos externos.
This drive has failed to read data {0} time(s) without being able to correct it. That is an early sign of a failing drive.	Este disco no pudo leer datos {0} vez/veces sin poder corregirlo. Es una señal temprana de que el disco está fallando.
This drive has failed to write data {0} time(s) without being able to correct it. That is an early sign of a failing drive.	Este disco no pudo escribir datos {0} vez/veces sin poder corregirlo. Es una señal temprana de que el disco está fallando.
This drive has logged {0} data error(s) of its own. That is an early sign of a failing drive.	Este disco anotó {0} error(es) de datos propios. Es una señal temprana de que el disco está fallando.
This drive has used most of its rated write life. It still works, but plan to replace it.	Este disco ya usó la mayor parte de su vida de escritura prevista. Todavía funciona, pero piense en cambiarlo.
This drive is too small. The image needs {0} and the drive is {1}.	Este disco es demasiado pequeño. La imagen necesita {0} y el disco tiene {1}.
This file is part of DRDirect Duplicate Finder and cannot be opened on its own.	Este archivo es parte de DRDirect Duplicate Finder y no se puede abrir solo.
This file is part of DRDirect PC Cleaner and cannot be opened on its own.	Este archivo es parte de DRDirect PC Cleaner y no se puede abrir solo.
This image is locked to the PC that made it. It can only be opened on that PC.	Esta imagen está bloqueada a la PC que la hizo. Solo se puede abrir en esa PC.
This is a DRDirect Rescue USB. It holds hidden boot files. Please do not change anything on it.	Esta es una USB de rescate DRDirect. Tiene archivos de arranque ocultos. Por favor, no cambie nada en ella.
This is a RAID set. Windows sees the combined drive the RAID controller presents, not the disks behind it.	Este es un conjunto RAID. Windows ve el disco combinado que presenta el controlador RAID, no los discos que hay detrás.
This is a long clean-up. It can look stuck for a while, so please let it finish. Only tick it if you are ready to wait.	Esta es una limpieza larga. Puede parecer trabada durante un rato, así que déjela terminar. Márquela solo si está listo para esperar.
This is a long repair. It can look stuck for a while, so please let it finish. You can keep using the PC, but it may feel slower. Only tick it if you are ready to wait.	Esta es una reparación larga. Puede parecer trabada durante un rato, así que déjela terminar. Puede seguir usando la PC, pero puede sentirse más lenta. Márquela solo si está listo para esperar.
This is a long scan. It can sit at the same percentage for a while, so please let it finish. Only tick it if you are ready to wait.	Este es un análisis largo. Puede quedarse en el mismo porcentaje durante un rato, así que déjelo terminar. Márquelo solo si está listo para esperar.
This is not a DRDirect image file.	Este no es un archivo de imagen DRDirect.
This is not an install record made by the DRDirect Uninstaller.	Este no es un registro de instalación hecho por el DRDirect Uninstaller.
This is only a reminder, and nothing is wrong with your files. Update PHP to 8.2.35, 8.3.36, 8.4.27 or 8.5.12 (or newer) when you can.	Esto es solo un recordatorio, y no les pasa nada a sus archivos. Actualice PHP a 8.2.35, 8.3.36, 8.4.27 u 8.5.12 (o más nuevo) cuando pueda.
This laptop is running on its battery.	Esta laptop está funcionando con la batería.
This note is kept for good and cannot be deleted.	Esta nota se guarda para siempre y no se puede borrar.
This only happens once after an update and can take up to a minute. Please wait...	Esto solo pasa una vez después de una actualización y puede tardar hasta un minuto. Espere por favor...
This only removes the report files. It does not undo any maintenance that was already run.	Esto solo quita los archivos de los informes. No deshace ningún mantenimiento que ya se hizo.
This page switches off the AI built into Windows and your browsers. Nothing is deleted and every change can be undone. Start with "What AI is on this PC?", then use "Turn off all AI". To change just one thing, open "Show each item" at the bottom.	Esta página desactiva la IA incluida en Windows y en sus navegadores. No se borra nada y cada cambio se puede deshacer. Empiece por "¿Qué IA hay en esta PC?" y después use "Desactivar toda la IA". Para cambiar una sola cosa, abra "Mostrar cada elemento" abajo.
This program has no uninstaller. Use the Forced uninstaller to remove what is left of it.	Este programa no tiene desinstalador. Use el Desinstalador forzado para quitar lo que queda de él.
This puts back every AI and browser setting the Cleaner changed on this PC, using the backups it saved.	Esto vuelve a poner cada ajuste de IA y de navegador que el Cleaner cambió en esta PC, con las copias que guardó.
This removes:	Esto quita:
This runs 'winget upgrade --all' and updates every app winget can update on this PC.	Esto ejecuta 'winget upgrade --all' y actualiza todas las aplicaciones que winget puede actualizar en esta PC.
This task is not on this PC, so there is nothing to change.	Esta tarea no está en esta PC, así que no hay nada que cambiar.
This user	Este usuario
This version of Windows does not offer the previous-installation cleanup, so Windows.old was left alone.	Esta versión de Windows no ofrece la limpieza de la instalación anterior, así que Windows.old se dejó como está.
This version of Windows does not provide the drive health information this check reads. Nothing was changed.	Esta versión de Windows no da los datos de salud de los discos que lee esta revisión. No se cambió nada.
This will remove {0} files and {1} settings that "{2}" added.	Esto quitará {0} archivos y {1} ajustes que agregó "{2}".
This will run now:	Esto se ejecutará ahora:
This will uninstall ALL of these from this PC:	Esto desinstalará TODO esto de esta PC:
This wipes the crash reports and Windows event logs on THIS PC, so Reliability Monitor starts again with a clean chart.	Esto borra los informes de errores y los registros de eventos de Windows en ESTA PC, para que el Monitor de confiabilidad empiece de nuevo con una gráfica limpia.
Thumbnail cache	Caché de miniaturas
Tick (or click on) one program in the list first.	Marque primero (o haga clic en) un programa de la lista.
Tick all	Marcar todo
Tick every item below, except the cookie item that signs you out	Marcar todos los elementos de abajo, menos el de las cookies que cierra sus sesiones
Tick the apps you want to remove first.	Marque primero las aplicaciones que quiere quitar.
Tick the programs you want to remove in the list, then click here.	Marque en la lista los programas que quiere quitar y después haga clic aquí.
Tightening the bolts...	Apretando los tornillos...
Time	Tiempo
Time taken: {0}	Tiempo que tardó: {0}
Time taken: {0} min {1} sec	Tiempo que tardó: {0} min {1} s
Time to clean. Do a Safe clean, or pick your own.	Hora de limpiar. Haga una limpieza Segura, o elija la suya.
Tip: Windows is running from {0}, so it is copied while in use. For a perfect copy, start the PC from the Rescue USB.	Consejo: Windows está funcionando desde {0}, así que se copia mientras está en uso. Para una copia perfecta, arranque la PC desde la USB de rescate.
Tip: Windows is running from {0}, so the image is made while it is in use. For a perfect image, make it from the Rescue USB.	Consejo: Windows está funcionando desde {0}, así que la imagen se hace mientras está en uso. Para una imagen perfecta, hágala desde la USB de rescate.
Tip: remove the program with the normal Remove button first, then use this to clean up what is left.	Consejo: quite primero el programa con el botón Quitar normal, y después use esto para limpiar lo que quede.
To check those disks, open the RAID controller program (for example Intel Rapid Storage, MegaRAID or the motherboard RAID tool).	Para revisar esos discos, abra el programa del controlador RAID (por ejemplo Intel Rapid Storage, MegaRAID o la herramienta RAID de la placa base).
To make another Rescue USB, use the Rescue USB button in DRDirect Clone & Backup. Copying these files is not enough.	Para hacer otra USB de rescate, use el botón USB de rescate en DRDirect Clonar y respaldar. Copiar estos archivos no basta.
To make it fit, Windows first makes {0} smaller ({1} to {2}). Nothing is deleted. This can take a few minutes. When the copy is done, {3} is put back to its full size.{4}	Para que quepa, Windows primero hace {0} más pequeño ({1} a {2}). No se borra nada. Esto puede tardar unos minutos. Cuando termina la copia, {3} vuelve a su tamaño completo.{4}
To remove this program completely later, click "Remove tracked install" and choose this record:	Para quitar este programa por completo más tarde, haga clic en "Quitar la instalación con seguimiento" y elija este registro:
To start a rescue, restart the PC from this USB. To use the app inside Windows, open DRDirect Clone & Backup.bat.	Para empezar un rescate, reinicie la PC desde esta USB. Para usar la aplicación dentro de Windows, abra DRDirect Clonar y respaldar.bat.
To turn any off, use Windows Settings > Apps > Startup. Nothing was changed.	Para desactivar alguno, use Configuración de Windows > Aplicaciones > Inicio. No se cambió nada.
Today	Hoy
Too small:	Demasiado pequeño:
Total	Total
Total time it took:	Tiempo total que tardó:
Total time it took: {0}:{1}:{2}	Tiempo total que tardó: {0}:{1}:{2}
Total time:      {0} seconds	Tiempo total:      {0} segundos
Total written so far: {0}.  Total read: {1}.	Total escrito hasta ahora: {0}.  Total leído: {1}.
Trial - 1 day left	Prueba - queda 1 día
Trial - {0} days left	Prueba - quedan {0} días
Trial ends today	La prueba termina hoy
Turn Hibernate back on	Volver a activar la Hibernación
Turn Hibernate off to free several GB, or back on	Desactivar la Hibernación para liberar varios GB, o volver a activarla
Turn Windows 11 extras back on	Volver a activar los extras de Windows 11
Turn back on	Volver a activar
Turn everything back on	Volver a activar todo
Turn off	Desactivar
Turn off Windows telemetry	Desactivar la telemetría de Windows
Turn off all AI	Desactivar toda la IA
Turn off all AI the Cleaner can switch off ({0} items)? Claude is left alone.	¿Desactivar toda la IA que el Cleaner puede desactivar ({0} elementos)? Claude se deja como está.
Turn off the Windows compatibility task	Desactivar la tarea de compatibilidad de Windows
Turn protection back on	Volver a activar la protección
Turn telemetry back on	Volver a activar la telemetría
Turn the compatibility task back on	Volver a activar la tarea de compatibilidad
Turn the raised 3D look of the Cleaner on or off	Activar o desactivar el aspecto 3D en relieve del Cleaner
Turning it off and on again, in our heads...	Apagándolo y encendiéndolo otra vez, en nuestra cabeza...
Turns every Windows and browser AI setting and website block on this page back on, exactly as it was before, and the "Managed by your organization" message goes away. Apps, and the switches in Gmail, Word and Edge, come back with their own "Reinstall" or "Turn back on" button.	Vuelve a activar cada ajuste de IA de Windows y de los navegadores y cada bloqueo de sitios web de esta página, exactamente como estaban antes, y el mensaje "Administrado por su organización" desaparece. Las aplicaciones, y los interruptores de Gmail, Word y Edge, vuelven con su propio botón "Reinstalar" o "Volver a activar".
Turns off "Improve inking and typing" and typing personalization, so Windows stops collecting what you type and write to tune its suggestions. Your current settings are saved first, and "Restore typing settings" puts them back.	Desactiva "Mejorar la escritura a mano y con el teclado" y la personalización de escritura, para que Windows deje de recoger lo que usted teclea y escribe para ajustar sus sugerencias. Primero se guardan sus ajustes actuales, y "Restaurar los ajustes de escritura" los vuelve a poner.
Turns off Gemini in Chrome, the AI Mode button, "Help me write", and the AI tab and history features. Passwords, bookmarks and sign-ins are not touched. Chrome will show "Managed by your organization" while this is on.	Desactiva Gemini en Chrome, el botón del Modo IA, "Ayúdame a escribir", y las funciones de IA de pestañas e historial. Las contraseñas, los marcadores y los inicios de sesión no se tocan. Chrome mostrará "Administrado por su organización" mientras esto esté activado.
Turns off Hibernate and Fast Startup and deletes the hibernation file, which is usually 3 to 12 GB. Sleep keeps working. You can switch Hibernate back on with the row below.	Desactiva la Hibernación y el Inicio rápido y borra el archivo de hibernación, que suele ocupar de 3 a 12 GB. La Suspensión sigue funcionando. Puede volver a activar la Hibernación con la fila de abajo.
Turns off Leo, the AI assistant built into Brave. Passwords, bookmarks and sign-ins are not touched. Brave will show "Managed by your organization" while this is on.	Desactiva Leo, el asistente de IA incluido en Brave. Las contraseñas, los marcadores y los inicios de sesión no se tocan. Brave mostrará "Administrado por su organización" mientras esto esté activado.
Turns off the AI chatbot sidebar, AI link previews and AI tab groups. Passwords, bookmarks and sign-ins are not touched. Firefox settings will say the browser is managed by your organization while this is on.	Desactiva la barra lateral del chatbot de IA, las vistas previas de enlaces con IA y los grupos de pestañas con IA. Las contraseñas, los marcadores y los inicios de sesión no se tocan. La configuración de Firefox dirá que el navegador lo administra su organización mientras esto esté activado.
Turns off the Copilot sidebar, Copilot reading the page, Copilot on the new tab page, and AI writing help. Passwords, bookmarks and sign-ins are not touched. Edge will show "Managed by your organization" while this is on.	Desactiva la barra lateral de Copilot, que Copilot lea la página, Copilot en la página de nueva pestaña y la ayuda de escritura con IA. Las contraseñas, los marcadores y los inicios de sesión no se tocan. Edge mostrará "Administrado por su organización" mientras esto esté activado.
Turns the Windows pop-ups from Wand off, or back on. Wand itself keeps working normally.	Desactiva las ventanas emergentes de Wand en Windows, o las vuelve a activar. Wand en sí sigue funcionando normal.
Type the program's name, pick its file or folder, or do both.	Escriba el nombre del programa, elija su archivo o carpeta, o haga las dos cosas.
Type: {0} in a USB dock or case	Tipo: {0} en una base o caja USB
Typing settings are back to how they were before the Cleaner changed them.	Los ajustes de escritura volvieron a como estaban antes de que el Cleaner los cambiara.
UPDATE	ACTUALIZAR
USB FLASH DRIVE	MEMORIA USB
USB stick(s) big enough (8 GB or more):	Memoria(s) USB lo bastante grandes (8 GB o más):
Unavailable	No disponible
Unblock AI websites	Desbloquear los sitios web de IA
Unchecked	Sin marcar
Undo last removal	Deshacer la última desinstalación
Uninstall	Desinstalar
Uninstall all AI	Desinstalar toda la IA
Uninstall command	Comando de desinstalación
Uninstall command (you can change it before running it):	Comando de desinstalación (puede cambiarlo antes de ejecutarlo):
Uninstall completely	Desinstalar por completo
Uninstall quietly	Desinstalar en silencio
Uninstaller	Desinstalador
Uninstaller missing	Falta el desinstalador
Uninstaller name	Nombre del desinstalador
Uninstalls Brave from this PC.	Desinstala Brave de esta PC.
Uninstalls Chrome from this PC. Bookmarks and passwords stay in your Google account.	Desinstala Chrome de esta PC. Los marcadores y las contraseñas se quedan en su cuenta de Google.
Uninstalls Firefox from this PC. Bookmarks and passwords stay in your Mozilla account.	Desinstala Firefox de esta PC. Los marcadores y las contraseñas se quedan en su cuenta de Mozilla.
Uninstalls the ChatGPT app. Chats saved in the ChatGPT account are not deleted, and the app can be installed again.	Desinstala la aplicación de ChatGPT. Los chats guardados en la cuenta de ChatGPT no se borran, y la aplicación se puede volver a instalar.
Uninstalls the Claude app. Chats saved in the Claude account are not deleted, and the app can be installed again.	Desinstala la aplicación de Claude. Los chats guardados en la cuenta de Claude no se borran, y la aplicación se puede volver a instalar.
Uninstalls the Microsoft 365 Copilot app (the Copilot chat and Office start page). Word, Excel, Outlook and your documents are not touched. It can be installed again from the Microsoft Store.	Desinstala la aplicación Microsoft 365 Copilot (el chat de Copilot y la página de inicio de Office). Word, Excel, Outlook y sus documentos no se tocan. Se puede volver a instalar desde Microsoft Store.
Uninstalls the Microsoft Copilot app for every account on this PC. It can be installed again from the Microsoft Store.	Desinstala la aplicación Microsoft Copilot de todas las cuentas de esta PC. Se puede volver a instalar desde Microsoft Store.
Unknown	Desconocido
Unknown maintenance task: {0}	Tarea de mantenimiento desconocida: {0}
Unregistered	No registrado
Unregistered application	Aplicación no registrada
Unregistered applications	Aplicaciones no registradas
Unregistered scan:	Análisis no registrado:
Unspecified	Sin especificar
Untick all	Desmarcar todo
Untick every item below	Desmarcar todos los elementos de abajo
Unverified	No verificado
Unverified certificate	Certificado no verificado
Up	Arriba
Up to date	Al día
Update	Actualizar
Update Cleanup	Limpieza de actualizaciones
Update Defender intelligence	Actualizar la inteligencia de Defender
Update all apps	Actualizar todas las aplicaciones
Update every app with winget, in a colour PowerShell window	Actualizar todas las aplicaciones con winget, en una ventana de PowerShell a color
Update failed: {0}	Falló la actualización: {0}
Update my apps	Actualizar mis aplicaciones
Update the Cleaner	Actualizar el Cleaner
Update this program	Actualizar este programa
Update {0} is available.	Hay disponible la actualización {0}.
Updated to {0}.	Actualizado a {0}.
Updated to {0}. Close and reopen this window to use it.	Actualizado a {0}. Cierre y vuelva a abrir esta ventana para usarlo.
Updates are not available in this copy.	Las actualizaciones no están disponibles en esta copia.
Updates available	Hay actualizaciones disponibles
Updates the apps installed on this PC using Windows Package Manager (winget). Your files and settings are not touched.	Actualiza las aplicaciones instaladas en esta PC con el Administrador de paquetes de Windows (winget). Sus archivos y ajustes no se tocan.
Updating apps in a colour PowerShell window. Close it when it says it has finished.	Actualizando las aplicaciones en una ventana de PowerShell a color. Ciérrela cuando diga que terminó.
Updating apps in a console window. Close it when it says it has finished.	Actualizando las aplicaciones en una ventana de consola. Ciérrela cuando diga que terminó.
Updating the Uninstaller	Actualizando el Uninstaller
Upgrade to the newest Windows 11 now? The Cleaner downloads Microsoft's own Windows 11 Setup Wizard and starts it. Your files and programs are kept. It takes about an hour and the PC restarts a few times, so keep it plugged in.	¿Actualizar ahora al Windows 11 más nuevo? El Cleaner descarga el Asistente de instalación de Windows 11 de Microsoft y lo inicia. Sus archivos y programas se conservan. Tarda más o menos una hora y la PC se reinicia unas cuantas veces, así que déjela conectada a la corriente.
Use "Check for driver updates" above. This asks Microsoft what drivers are available for this PC and installs nothing.	Use "Buscar actualizaciones de controladores" de arriba. Esto le pregunta a Microsoft qué controladores hay para esta PC y no instala nada.
Use this folder	Usar esta carpeta
Use this only for a program that is already gone. The entry is backed up first, so Undo can put it back.	Use esto solo para un programa que ya no está. Primero se hace copia de la entrada, así que Deshacer la puede volver a poner.
Valid	Válido
Value	Valor
Verified	Comprobado
Verified certificate	Certificado comprobado
Version	Versión
Version {0}	Versión {0}
Version {0}  (you have {1})	Versión {0}  (usted tiene {1})
Version {0} is ready. Click here, then press Check for updates.	La versión {0} está lista. Haga clic aquí y después presione Buscar actualizaciones.
Version {0} is ready. Click to see what changed and install it.	La versión {0} está lista. Haga clic para ver qué cambió e instalarla.
Very good	Muy bien
Video stream	Secuencia de video
Videos	Videos
View results	Ver resultados
Virus	Virus
Virus protection is off	La protección antivirus está desactivada
Virus protection: Microsoft Defender real-time protection is OFF.	Protección antivirus: la protección en tiempo real de Microsoft Defender está DESACTIVADA.
Virus protection: Microsoft Defender real-time protection is on.	Protección antivirus: la protección en tiempo real de Microsoft Defender está activada.
Virus protection: no active antivirus was found on this PC.	Protección antivirus: no se encontró ningún antivirus activo en esta PC.
Virus protection: {0} is protecting this PC.	Protección antivirus: {0} está protegiendo esta PC.
Voice recording	Grabación de voz
Vulnerable	Vulnerable
WARNING - Rescue USB	ADVERTENCIA - USB de rescate
WAV audio	Audio WAV
WINDOWS HEALTH	SALUD DE WINDOWS
WMA audio	Audio WMA
WMV video	Video WMV
Wait for it to finish, then try again. Starting another now would cancel the progress you can see.	Espere a que termine y vuelva a intentarlo. Empezar otro ahora cancelaría el avance que ve.
Waiting	Esperando
Waiting for another Windows repair to finish first…	Esperando primero a que termine otra reparación de Windows…
Waiting for programs to close	Esperando a que se cierren los programas
Waiting for the drive to be read	Esperando a que se lea el disco
Waiting for the file to be written	Esperando a que se escriba el archivo
Wand pop-ups	Ventanas emergentes de Wand
Wand pop-ups are now turned off.	Las ventanas emergentes de Wand ya están desactivadas.
Wand pop-ups are turned back on.	Las ventanas emergentes de Wand están activadas otra vez.
Wand still works normally. Messages inside the Wand window itself are not affected.	Wand sigue funcionando normal. Los mensajes dentro de la propia ventana de Wand no se tocan.
Warning	Advertencia
Web and Bing results are now off in Start search. Sign out and back in for it to take effect. "Turn back on" removes it.	Los resultados web y de Bing ya están desactivados en la búsqueda de Inicio. Cierre sesión y vuelva a entrar para que se aplique. "Volver a activar" lo quita.
Web and Bing results in Start search: {0}	Resultados web y de Bing en la búsqueda de Inicio: {0}
WebM video	Video WebM
WebP image	Imagen WebP
Well-known junk programs: none found.	Programas basura conocidos: no se encontró ninguno.
What AI is on this PC?	¿Qué IA hay en esta PC?
What Advanced does	Qué hace Avanzado
What Medium does	Qué hace Medio
What Safe mode does	Qué hace el modo Seguro
What do you want to do?	¿Qué quiere hacer?
What is inside this PC, and where there is room to improve it. Nothing here is changed or installed.	Lo que hay dentro de esta PC, y dónde hay margen para mejorarla. Aquí no se cambia ni se instala nada.
What is on the USB now will be replaced. It starts this PC only.	Lo que hay ahora en la USB se reemplazará. Solo arranca esta PC.
What is on {0} now will be replaced by the copy.	Lo que hay ahora en {0} se reemplazará con la copia.
What is on {0} now will be replaced.	Lo que hay ahora en {0} se reemplazará.
What is on {0} now will be replaced.{1}	Lo que hay ahora en {0} se reemplazará.{1}
What to do: clean the dust out of the fans, and keep the vents clear.	Qué hacer: limpie el polvo de los ventiladores y deje las rejillas despejadas.
What to do: make sure the power cable is pushed in firmly at both ends. If it keeps happening, the power supply may need checking.	Qué hacer: compruebe que el cable de corriente esté bien metido en los dos extremos. Si sigue pasando, puede que haya que revisar la fuente de alimentación.
What to do: run "Check my RAM" and "Check my drives". If they keep coming back, have the PC looked at.	Qué hacer: ejecute "Revisar mi RAM" y "Revisar mis discos". Si siguen apareciendo, lleve la PC a revisar.
What to do: run "Check my RAM" and "Fix Windows". If it keeps happening, have the PC looked at.	Qué hacer: ejecute "Revisar mi RAM" y "Arreglar Windows". Si sigue pasando, lleve la PC a revisar.
What to do: run "Fix Windows" (Windows Update repair), then restart and check for updates again.	Qué hacer: ejecute "Arreglar Windows" (reparación de Windows Update), después reinicie y vuelva a buscar actualizaciones.
What to do: switch the PC off and blow the dust out of the fans with compressed air.	Qué hacer: apague la PC y sople el polvo de los ventiladores con aire comprimido.
What to do: update that program, or uninstall it and install it again.	Qué hacer: actualice ese programa, o desinstálelo y vuelva a instalarlo.
Whatever you last copied	Lo último que copió
When Notepad starts	Cuando se abre el Bloc de notas
When everything has finished, Windows needs to restart or shut down. Choose below which, and when. You get a countdown first, and you can cancel it or go sooner.	Cuando todo termine, Windows tiene que reiniciarse o apagarse. Elija abajo cuál, y cuándo. Primero hay una cuenta atrás, y puede cancelarla o hacerlo antes.
When should Windows restart or shut down after the clean?	¿Cuándo debe Windows reiniciarse o apagarse después de la limpieza?
When the clean-up finishes, restart Windows:	Cuando termine la limpieza, reiniciar Windows:
When the window opens	Cuando se abre la ventana
When you open Notepad, you get a clean, empty page. Old notes will not pop up anymore. Your saved files are not touched.	Cuando abra el Bloc de notas, tendrá una página limpia y vacía. Las notas viejas ya no aparecerán. Sus archivos guardados no se tocan.
Whispering encouragement to your PC...	Dándole ánimos a su PC en voz baja...
Why your {0}: drive needs space	Por qué su disco {0}: necesita espacio
Window closed	Ventana cerrada
Window opening	Abriendo la ventana
Windows 11 ads and suggestions are back to how they were before the Cleaner changed them.	Los anuncios y sugerencias de Windows 11 volvieron a como estaban antes de que el Cleaner los cambiara.
Windows 11 ads and suggestions are off. Sign out and back in to see the full effect. Your previous settings were saved; "Turn Windows 11 extras back on" puts them back.	Los anuncios y sugerencias de Windows 11 están desactivados. Cierre sesión y vuelva a entrar para ver el efecto completo. Sus ajustes anteriores se guardaron; "Volver a activar los extras de Windows 11" los vuelve a poner.
Windows 11: turn off ads and suggestions	Windows 11: desactivar anuncios y sugerencias
Windows Defender history log	Registro del historial de Windows Defender
Windows Disk Cleanup	Liberador de espacio en disco de Windows
Windows Disk Cleanup finished with exit code {0}.	El Liberador de espacio en disco de Windows terminó con el código de salida {0}.
Windows Disk Cleanup stopped doing anything for {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed. Restarting the PC usually clears this.	El Liberador de espacio en disco de Windows dejó de hacer nada durante {0} minutos, así que el Cleaner lo cerró y siguió con el resto del análisis. No se dañó nada. Reiniciar la PC suele arreglar esto.
Windows Disk Cleanup was already open on this PC, so the Cleaner did not start a second one. Close Disk Cleanup and run this step again.	El Liberador de espacio en disco de Windows ya estaba abierto en esta PC, así que el Cleaner no abrió otro. Cierre el Liberador de espacio en disco y vuelva a ejecutar este paso.
Windows Disk Cleanup was still running after {0} minutes, so the Cleaner closed it and carried on with the rest of the scan. Nothing was harmed.	El Liberador de espacio en disco de Windows seguía funcionando después de {0} minutos, así que el Cleaner lo cerró y siguió con el resto del análisis. No se dañó nada.
Windows Error Reporting queue	Cola del Informe de errores de Windows
Windows Event Logs	Registros de eventos de Windows
Windows ISO file (*.iso)|*.iso	Archivo ISO de Windows (*.iso)|*.iso
Windows Search: turn off web and Bing results	Búsqueda de Windows: desactivar los resultados web y de Bing
Windows Search: turn web and Bing results back on	Búsqueda de Windows: volver a activar los resultados web y de Bing
Windows Store apps	Aplicaciones de la Tienda Windows
Windows Store apps...	Aplicaciones de la Tienda Windows...
Windows Update could not be started: {0}	No se pudo iniciar Windows Update: {0}
Windows Update could not finish:	Windows Update no pudo terminar:
Windows Update download cache	Caché de descargas de Windows Update
Windows Update is busy or waiting for a restart, so its download cache was left alone. Try again after restarting.	Windows Update está ocupado o esperando un reinicio, así que su caché de descargas se dejó como está. Vuelva a intentarlo después de reiniciar.
Windows Update needs a look	Hay que revisar Windows Update
Windows Update repair	Reparación de Windows Update
Windows Update repair was skipped because it already ran within the last 30 days.	Se omitió la reparación de Windows Update porque ya se hizo en los últimos 30 días.
Windows Update: automatic updates are turned off by a policy setting. The Cleaner does not change policies.	Windows Update: las actualizaciones automáticas están desactivadas por un ajuste de directiva. El Cleaner no cambia las directivas.
Windows Update: on, but the last update was installed {0} days ago. Open Settings > Windows Update and install what is waiting.	Windows Update: activado, pero la última actualización se instaló hace {0} días. Abra Configuración > Windows Update e instale lo que está esperando.
Windows Update: on.	Windows Update: activado.
Windows Update: on. Last update installed {0}.	Windows Update: activado. Última actualización instalada: {0}.
Windows Update: switched OFF, so this PC is not getting security fixes.	Windows Update: DESACTIVADO, así que esta PC no está recibiendo arreglos de seguridad.
Windows already saved a restore point in the last day, so it did not make another. That one still protects this PC.	Windows ya guardó un punto de restauración en el último día, así que no hizo otro. Ese todavía protege esta PC.
Windows and application temporary folders	Carpetas temporales de Windows y de las aplicaciones
Windows cannot make {0} small enough for the target. The smallest it allows now is {1}, and the target has room for {2}. Some Windows files that cannot be moved (often the page file or hibernation file) sit far into the drive. Nothing was copied and nothing was changed.	Windows no puede hacer {0} lo bastante pequeño para el destino. Lo más pequeño que permite ahora es {1}, y el destino tiene espacio para {2}. Algunos archivos de Windows que no se pueden mover (a menudo el archivo de paginación o el de hibernación) están muy adentro del disco. No se copió nada y no se cambió nada.
Windows cannot tell whether a newer BIOS exists. Check the manufacturer support page for the board above.	Windows no puede saber si hay un BIOS más nuevo. Revise la página de soporte del fabricante para la placa de arriba.
Windows could not be copied in parts (DISM code {0}).	Windows no se pudo copiar por partes (código DISM {0}).
Windows could not be prepared (DISM code {0}).	Windows no se pudo preparar (código DISM {0}).
Windows could not download the files it needs to repair itself ({0}). Check the internet connection and that Windows Update works, then run {1} again.	Windows no pudo descargar los archivos que necesita para repararse ({0}). Revise la conexión a Internet y que Windows Update funcione, y vuelva a ejecutar {1}.
Windows could not reach the update service. Check the internet connection and try again.	Windows no pudo llegar al servicio de actualizaciones. Revise la conexión a Internet y vuelva a intentarlo.
Windows could not run System File Checker right now. Restart the PC and run it again.	Windows no pudo ejecutar el Comprobador de archivos de sistema ahora mismo. Reinicie la PC y vuelva a ejecutarlo.
Windows could not turn Hibernate off (exit code {0}).	Windows no pudo desactivar la Hibernación (código de salida {0}).
Windows could not turn Hibernate on (exit code {0}).	Windows no pudo activar la Hibernación (código de salida {0}).
Windows did not answer. Try again in a moment.	Windows no respondió. Vuelva a intentarlo en un momento.
Windows did not list the memory sticks. Some PCs hide this.	Windows no mostró los módulos de memoria. Algunas PC lo ocultan.
Windows did not make {0} small enough. Nothing was copied.	Windows no hizo {0} lo bastante pequeño. No se copió nada.
Windows did not provide a Local AppData folder.	Windows no dio una carpeta Local AppData.
Windows did not return any hardware details on this PC.	Windows no devolvió ningún dato de hardware en esta PC.
Windows does not allow Edge to be uninstalled.	Windows no permite desinstalar Edge.
Windows does not allow Edge to be uninstalled. Use "Turn off" for its AI instead.	Windows no permite desinstalar Edge. Use "Desactivar" para su IA.
Windows does not let Edge be uninstalled. Turn its AI off instead.	Windows no deja desinstalar Edge. Desactive su IA.
Windows found damage in its component store and repaired it. Restart the PC to finish.	Windows encontró daños en su almacén de componentes y los reparó. Reinicie la PC para terminar.
Windows has a repair waiting for a restart, so System File Checker cannot run yet. Restart the PC and run it again.	Windows tiene una reparación esperando un reinicio, así que el Comprobador de archivos de sistema todavía no puede ejecutarse. Reinicie la PC y vuelva a ejecutarlo.
Windows has an update or repair waiting for a restart ({0}). Restart the PC and run {1} again.	Windows tiene una actualización o reparación esperando un reinicio ({0}). Reinicie la PC y vuelva a ejecutar {1}.
Windows has been running for {0} day(s) {1} hour(s).	Windows lleva funcionando {0} día(s) y {1} hora(s).
Windows has recorded no memory hardware errors in the last 30 days.	Windows no ha anotado errores de hardware de memoria en los últimos 30 días.
Windows install or repair	Instalación o reparación de Windows
Windows installed	Windows instalado
Windows is making {0} smaller for the backup. This can take a few minutes - please wait...	Windows está haciendo {0} más pequeño para la copia de seguridad. Esto puede tardar unos minutos - espere por favor...
Windows is making {0} smaller so the copy fits. This can take a few minutes - please wait...	Windows está haciendo {0} más pequeño para que quepa la copia. Esto puede tardar unos minutos - espere por favor...
Windows is running from the drive you chose to copy onto, so it cannot be overwritten from inside Windows.	Windows está funcionando desde el disco que eligió para copiar encima, así que no se puede sobrescribir desde dentro de Windows.
Windows is running from this drive, so it cannot be overwritten from inside Windows. Restore it from the rescue USB instead.	Windows está funcionando desde este disco, así que no se puede sobrescribir desde dentro de Windows. Restáurelo desde la USB de rescate.
Windows is up to date. Nothing to install.	Windows está al día. No hay nada que instalar.
Windows needs room to breathe. A drive that is nearly full stops working properly, and without free space things start to go wrong. If it stays this full:	Windows necesita espacio para respirar. Un disco casi lleno deja de funcionar bien, y sin espacio libre las cosas empiezan a fallar. Si se queda así de lleno:
Windows no longer collects typing and handwriting to tune its suggestions. Your previous settings were saved; "Restore typing settings" puts them back.	Windows ya no recoge lo que teclea y escribe a mano para ajustar sus sugerencias. Sus ajustes anteriores se guardaron; "Restaurar los ajustes de escritura" los vuelve a poner.
Windows noted {0} hardware hiccup(s) in the last 30 days.	Windows anotó {0} problema(s) de hardware en los últimos 30 días.
Windows only shares temperature, life left, age and power-on counts with an administrator. Open the Cleaner as administrator to see them.	Windows solo da la temperatura, la vida restante, la edad y los conteos de encendido a un administrador. Abra el Cleaner como administrador para verlos.
Windows ransomware protection (Controlled folder access) is on, so it will stop the DRDirect Uninstaller from removing leftovers in folders like Documents and Desktop.	La protección contra ransomware de Windows (Acceso controlado a carpetas) está activada, así que impedirá que el DRDirect Uninstaller quite restos en carpetas como Documentos y Escritorio.
Windows recorded {0} hardware error(s) mentioning memory in the last 30 days. That can mean faulty or badly seated RAM. Run the "Memory test" in Fix Windows to check it properly.	Windows anotó {0} error(es) de hardware relacionados con la memoria en los últimos 30 días. Eso puede querer decir que la RAM está defectuosa o mal colocada. Ejecute la "Prueba de memoria" en Arreglar Windows para revisarla bien.
Windows repairs are separate from cleanup. Creating a restore point is recommended before repair operations.	Las reparaciones de Windows están separadas de la limpieza. Se recomienda crear un punto de restauración antes de las reparaciones.
Windows reports this drive as "{0}". Back up anything important on it now and have the drive replaced.	Windows informa que este disco está "{0}". Haga copia ya de todo lo importante que tenga y cambie el disco.
Windows reports this drive as healthy.	Windows informa que este disco está sano.
Windows reports this drive status as: {0}.	Windows informa este estado del disco: {0}.
Windows restart scheduled for 5 seconds. Save any remaining work now.	Reinicio de Windows programado en 5 segundos. Guarde ahora el trabajo que le quede.
Windows shut down scheduled for 5 seconds. Save any remaining work now.	Apagado de Windows programado en 5 segundos. Guarde ahora el trabajo que le quede.
Windows still has this task in its old state. It is protected, and this PC would not let it be changed. Nothing else was affected.	Windows todavía tiene esta tarea como estaba. Está protegida, y esta PC no dejó cambiarla. No se tocó nada más.
Windows stopped and restarted on its own {0} time(s) in the last 30 days.	Windows se detuvo y se reinició solo {0} vez/veces en los últimos 30 días.
Windows telemetry is off: {0} service(s) and {1} scheduled task(s) switched off, and the data-collection policies set (Windows, Edge, Chrome, Brave, Firefox, NVIDIA, Office). Your previous settings were saved; "Turn telemetry back on" puts them back.	La telemetría de Windows está desactivada: se desactivaron {0} servicio(s) y {1} tarea(s) programada(s), y se configuraron las directivas de recogida de datos (Windows, Edge, Chrome, Brave, Firefox, NVIDIA, Office). Sus ajustes anteriores se guardaron; "Volver a activar la telemetría" los vuelve a poner.
Windows temporary files	Archivos temporales de Windows
Windows took too long to save a restore point, so the Cleaner stopped waiting and carried on. Nothing was changed by this step.	Windows tardó demasiado en guardar un punto de restauración, así que el Cleaner dejó de esperar y siguió. Este paso no cambió nada.
Windows updates	Actualizaciones de Windows
Windows was NOT added:	Windows NO se agregó:
Windows will restart in {0} to finish the repairs. Save your work. Click Restart now to go sooner, or Restart later to cancel.	Windows se reiniciará en {0} para terminar las reparaciones. Guarde su trabajo. Haga clic en Reiniciar ahora para hacerlo antes, o en Reiniciar más tarde para cancelar.
Windows will shut down in {0} because the clean is done. Save your work. Click Shut down now to go sooner, or Cancel shut down to stop it.	Windows se apagará en {0} porque terminó la limpieza. Guarde su trabajo. Haga clic en Apagar ahora para hacerlo antes, o en Cancelar el apagado para detenerlo.
Windows would not let go of {0} because the Cleaner is not running as administrator. Close it and open it with Run as administrator.	Windows no quiso soltar {0} porque el Cleaner no se está ejecutando como administrador. Ciérrelo y ábralo con Ejecutar como administrador.
Windows would not let go of {0}. Close File Explorer windows and run it again.	Windows no quiso soltar {0}. Cierre las ventanas del Explorador de archivos y vuelva a ejecutarlo.
Windows would not switch off {0} item(s): {1}. Windows protects some of its own tasks; the rest of the list is done.	Windows no quiso desactivar {0} elemento(s): {1}. Windows protege algunas de sus propias tareas; el resto de la lista está hecho.
Windows' own Windows Update does the work, in a separate window that shows each update.	El propio Windows Update de Windows hace el trabajo, en una ventana aparte que muestra cada actualización.
Windows: put Recall back	Windows: volver a poner Recall
Windows: remove the Copilot app	Windows: quitar la aplicación de Copilot
Windows: remove the Microsoft 365 Copilot app	Windows: quitar la aplicación Microsoft 365 Copilot
Windows: turn Recall and the AI in Paint and Notepad back on	Windows: volver a activar Recall y la IA de Paint y el Bloc de notas
Windows: turn off Recall and AI in Paint and Notepad	Windows: desactivar Recall y la IA de Paint y el Bloc de notas
Windows: uninstall Recall completely	Windows: desinstalar Recall por completo
Wipes free space on SSD and NVMe drives; files you keep are not touched	Borra el espacio libre de los discos SSD y NVMe; los archivos que conserva no se tocan
Word and Excel: turn Copilot back on	Word y Excel: volver a activar Copilot
Word and Excel: turn off Copilot	Word y Excel: desactivar Copilot
Word document	Documento de Word
Word is not installed on this PC. Nothing was opened.	Word no está instalado en esta PC. No se abrió nada.
Word is opening. Click File > Options > Copilot, tick Enable Copilot and click OK, then close and reopen Word. Do the same in Excel and PowerPoint.	Word se está abriendo. Haga clic en Archivo > Opciones > Copilot, marque Habilitar Copilot y haga clic en Aceptar, después cierre y vuelva a abrir Word. Haga lo mismo en Excel y PowerPoint.
Word is opening. Click File > Options > Copilot, untick Enable Copilot and click OK, then close and reopen Word. Do the same in Excel and PowerPoint.	Word se está abriendo. Haga clic en Archivo > Opciones > Copilot, desmarque Habilitar Copilot y haga clic en Aceptar, después cierre y vuelva a abrir Word. Haga lo mismo en Excel y PowerPoint.
Writing the image file	Escribiendo el archivo de imagen
X days left	Quedan X días
YOU MAKE THE LAST CLICK	EL ÚLTIMO CLIC ES SUYO
YOU WILL BE SIGNED OUT of every website. Before you tick it, make sure you have ALL the details to get back in: your email accounts, your Google account, your Microsoft and Apple accounts, and every other password you use.	SE CERRARÁ SU SESIÓN en todos los sitios web. Antes de marcarlo, asegúrese de tener TODOS los datos para volver a entrar: sus cuentas de correo, su cuenta de Google, sus cuentas de Microsoft y Apple, y todas las demás contraseñas que usa.
Yes	Sí
Yes below to open Clean my PC and clear junk files, then use Find large files, or move photos and videos to another drive. Try to keep at least 20% of the drive free.	Sí abajo para abrir Limpiar mi PC y quitar los archivos basura, y después use Buscar archivos grandes, o mueva fotos y videos a otro disco. Trate de dejar al menos un 20 % del disco libre.
Yes, go ahead with	Sí, adelante con
Yes, review and run	Sí, revisar y ejecutar
Yes: Windows makes {0} smaller just for the backup (this can take a few minutes, nothing is deleted), and puts it back to its full size when the backup is done.	Sí: Windows hace {0} más pequeño solo para la copia de seguridad (puede tardar unos minutos, no se borra nada), y lo vuelve a su tamaño completo cuando termina la copia.
Yesterday	Ayer
You are still running the version you have.	Sigue usando la versión que tiene.
You are up to date.	Está al día.
You can keep using the PC. If an update needs a restart, the window says so - nothing restarts by itself.	Puede seguir usando la PC. Si una actualización necesita reiniciar, la ventana lo dice - nada se reinicia solo.
You can still restart sooner, or cancel the restart, from the progress page.	Todavía puede reiniciar antes, o cancelar el reinicio, desde la página de avance.
You do not have a Rescue USB yet. Make one now and keep it somewhere safe.	Todavía no tiene una USB de rescate. Haga una ahora y guárdela en un lugar seguro.
You saved 0 bytes	Ahorró 0 bytes
You saved {0}	Ahorró {0}
Your PC got too warm and slowed itself down {0} times in the last 30 days.	Su PC se calentó demasiado y se puso más lenta sola {0} veces en los últimos 30 días.
Your PC is running hot right now ({0} C).	Su PC está muy caliente ahora mismo ({0} C).
Your PC turned off by itself {0} times in the last 30 days.	Su PC se apagó sola {0} veces en los últimos 30 días.
Your PC will {0} in 60 seconds.	Su PC va a {0} en 60 segundos.
Your Windows {0} scan is overdue. It was last done: {1}.	Su análisis {0} de Windows está atrasado. La última vez fue: {1}.
Your choice: one click uninstalls every AI app and browser listed below that can be removed. Claude is always left alone, and Edge cannot be removed by Windows. You are asked to confirm first.	Usted decide: un clic desinstala cada aplicación de IA y cada navegador de la lista de abajo que se pueda quitar. Claude siempre se deja como está, y Windows no permite quitar Edge. Primero se le pide confirmar.
Your last Rescue USB was made on {0} ({1}).	Su última USB de rescate se hizo el {0} ({1}).
Your own files and any duplicates you kept are not touched, and neither is the DRDirect PC Cleaner. Your Duplicate Finder licence is kept unless you tick the box below.	Sus propios archivos y los duplicados que conservó no se tocan, ni tampoco DRDirect PC Cleaner. Su licencia del Duplicate Finder se conserva a menos que marque la casilla de abajo.
Your own files, browsers and logins are not touched. Your reports, licence and the Uninstaller's safe copies are kept unless you tick the box below.	Sus propios archivos, navegadores e inicios de sesión no se tocan. Sus informes, su licencia y las copias de seguridad del Uninstaller se conservan a menos que marque la casilla de abajo.
Your recent changes	Sus cambios recientes
Your {0}: drive is {1}% full	Su disco {0}: está lleno al {1} %
Your {0}: drive is {1}% full ({2}).	Su disco {0}: está lleno al {1} % ({2}).
Zip archive	Archivo comprimido Zip
Zoom is not installed on this PC. Nothing was opened.	Zoom no está instalado en esta PC. No se abrió nada.
Zoom is opening. Click Settings (the gear, bottom left) > General, scroll to AI and click Manage, and tick the features you want back on.	Zoom se está abriendo. Haga clic en Configuración (el engranaje, abajo a la izquierda) > General, baje hasta IA, haga clic en Administrar y marque las funciones que quiere volver a activar.
Zoom: turn AI Companion back on	Zoom: volver a activar AI Companion
Zoom: turn off AI Companion	Zoom: desactivar AI Companion
[Windows drive]	[Disco de Windows]
_Basic operations	_Operaciones básicas
_Quick filters	_Filtros rápidos
a Windows program that malware often hides behind	un programa de Windows detrás del que a menudo se esconde el malware
a file type programs and scripts use	un tipo de archivo que usan los programas y los scripts
a whole drive or a system folder	un disco entero o una carpeta del sistema
all done	todo listo
and	y
are both inside	están los dos dentro de
at least 8 GB	al menos 8 GB
back on	activado otra vez
cannot check	no se puede revisar
cleanup jobs done	trabajos de limpieza hechos
close these programs	cierre estos programas
could not open:	no se pudo abrir:
every file type - the most thorough, and the slowest	todos los tipos de archivo - lo más completo, y lo más lento
everything off	todo desactivado
first, then run this again. Nothing was erased.	primero, y después vuelva a ejecutar esto. No se borró nada.
for life	de por vida
iCloud cache	Caché de iCloud
less than a day	menos de un día
less than an hour ago	hace menos de una hora
more than 10 years	más de 10 años
nd window	.ª ventana
never scanned	nunca analizado
no file system	sin sistema de archivos
no letter	sin letra
no time limit	sin límite de tiempo
normal hard drive speed	velocidad normal de disco duro
not installed	no instalado
not responding	no responde
nothing to do	nada que hacer
on this PC.	en esta PC.
one after the other	uno detrás de otro
only looks	solo mira
only one window	una sola ventana
partition {0}	partición {0}
please wait	espere por favor
put it back	volver a ponerlo
quietly, without asking for each one	en silencio, sin preguntar por cada uno
restart	reiniciarse
roughly {0} more month(s)	unos {0} mes(es) más
roughly {0} more year(s)	unos {0} año(s) más
security and privacy	seguridad y privacidad
showed no progress for {0} minutes	no mostró avance durante {0} minutos
shut down	apagarse
slow (old hard drive, eMMC or USB)	lento (disco duro viejo, eMMC o USB)
st window	.ª ventana
stayed at {0}% for {1} minutes	se quedó en {0} % durante {1} minutos
switched off	desactivado
switched on	activado
the Duplicate Finder	el Duplicate Finder
the USB	la USB
the Uninstaller	el Uninstaller
the cleaning	la limpieza
to clean up your PC  →  3 Choices.	para limpiar su PC  →  3 opciones.
today	hoy
today, {0}	hoy, {0}
too old, no official fix - move to a newer PHP	demasiado viejo, sin arreglo oficial - pase a un PHP más nuevo
turn back on	volver a activar
until {0}	hasta {0}
update ready	actualización lista
version not recognised - check it yourself	versión no reconocida - revísela usted mismo
waiting its turn	esperando su turno
was still not finished after {0} minutes	todavía no había terminado después de {0} minutos
winget (Windows Package Manager) is not installed on this PC.	winget (Administrador de paquetes de Windows) no está instalado en esta PC.
winget is installed.	winget está instalado.
winget is not installed, so apps were not updated.	winget no está instalado, así que no se actualizaron las aplicaciones.
worn - it runs out sooner than when new	gastada - se acaba antes que cuando era nueva
worn out - consider replacing the battery	muy gastada - piense en cambiar la batería
yesterday	ayer
yesterday, {0}	ayer, {0}
your Windows drive	su disco de Windows
{0}   Please do not remove the USB.   Running for {1}	{0}   Por favor, no quite la USB.   Funcionando desde hace {1}
{0}  ({1} free)	{0}  ({1} libres)
{0} - due in	{0} - toca en
{0} - next in	{0} - el próximo en
{0} - no model name reported, see the motherboard below	{0} - no informó el nombre del modelo, vea la placa base abajo
{0} - over a year old	{0} - de más de un año
{0} - over two years old	{0} - de más de dos años
{0} - overdue by	{0} - atrasado por
{0} - room to add more	{0} - hay espacio para agregar más
{0} AI item(s) are on or installed. Pick "Turn off" for them on the AI Remover page. Nothing was changed.	Hay {0} elemento(s) de IA activados o instalados. Elija "Desactivar" para ellos en la página de quitar IA. No se cambió nada.
{0} AI item(s) still on - pick "Turn off" for them on this page.	Todavía hay {0} elemento(s) de IA activados - elija "Desactivar" para ellos en esta página.
{0} Defender exclusion(s) configured	{0} exclusión(es) de Defender configuradas
{0} GB at {1} MHz	{0} GB a {1} MHz
{0} IDENTICAL COPIES  -  {1} each	{0} COPIAS IDÉNTICAS  -  {1} cada una
{0} PHP install(s) found:	Se encontraron {0} instalación(es) de PHP:
{0} Windows update(s) failed to install and have not installed since:	{0} actualización(es) de Windows fallaron al instalarse y no se han instalado desde:
{0} built-in AI: {1}	IA incluida en {0}: {1}
{0} can be reclaimed across {1} set{2}.	Se pueden recuperar {0} en {1} grupo(s).
{0} check{1} finished. Nothing was changed on this PC.	{0} revisión(es) terminada(s). No se cambió nada en esta PC.
{0} cloud files were included in this scan. Any that were online-only had to be downloaded to be compared.	Se incluyeron {0} archivos en la nube en este análisis. Los que estaban solo en línea tuvieron que descargarse para compararlos.
{0} cloud files were skipped - they are not stored on this PC, so checking them would download every one. Tick 'Include OneDrive / Google Drive / iCloud files' above to compare them anyway.	Se omitieron {0} archivos en la nube - no están guardados en esta PC, así que revisarlos descargaría cada uno. Marque 'Incluir archivos de OneDrive / Google Drive / iCloud' arriba para compararlos de todos modos.
{0} could not be confirmed as Microsoft's, so it was not run. Nothing was changed on the USB.	No se pudo confirmar que {0} sea de Microsoft, así que no se ejecutó. No se cambió nada en la USB.
{0} could not be removed: {1}	No se pudo quitar {0}: {1}
{0} could not be switched on: {1}	No se pudo activar {0}: {1}
{0} could not be uninstalled: {1}	No se pudo desinstalar {0}: {1}
{0} could not run: {1}	{0} no pudo ejecutarse: {1}
{0} days	{0} días
{0} days ago	hace {0} días
{0} did not report a result. It was most likely stopped before it finished.	{0} no dio ningún resultado. Lo más probable es que se detuviera antes de terminar.
{0} did nothing{1} for {2} minutes (no processor or disk work), so the Cleaner stopped it. Windows was most likely busy with an update or waiting for a restart. Restart the PC, let Windows Update finish, then run it again. Nothing was changed.	{0} no hizo nada{1} durante {2} minutos (sin trabajo de procesador ni de disco), así que el Cleaner lo detuvo. Lo más probable es que Windows estuviera ocupado con una actualización o esperando un reinicio. Reinicie la PC, deje que Windows Update termine y vuelva a ejecutarlo. No se cambió nada.
{0} driver update(s) are available for this PC.	Hay {0} actualización(es) de controladores disponibles para esta PC.
{0} drives report a problem	{0} discos informan de un problema
{0} duplicate sets found  -  {1} files ticked  -  {2} will be freed	Se encontraron {0} grupos de duplicados  -  {1} archivos marcados  -  se liberarán {2}
{0} duplicate {1} moved to the Recycle Bin. One copy of each was kept.	Se movieron {0} duplicado(s) a la Papelera de reciclaje. Se conservó una copia de cada uno.
{0} entry(s) in the Run box	{0} entrada(s) en el cuadro Ejecutar
{0} file types - much faster than scanning everything	{0} tipos de archivo - mucho más rápido que analizarlo todo
{0} finished with error {1}.	{0} terminó con el error {1}.
{0} finished with exit code {1}.	{0} terminó con el código de salida {1}.
{0} finished.	{0} terminó.
{0} finished. Restart the PC to complete it.	{0} terminó. Reinicie la PC para completarlo.
{0} free on {1}:	{0} libres en {1}:
{0} has a forced setting: {1} = {2}	{0} tiene un ajuste forzado: {1} = {2}
{0} has an extension that cannot be removed: {1}	{0} tiene una extensión que no se puede quitar: {1}
{0} has been removed from this PC.	{0} se quitó de esta PC.
{0} has no silent uninstaller: Settings > Apps > Installed apps > {1} > Uninstall.	{0} no tiene desinstalador silencioso: Configuración > Aplicaciones > Aplicaciones instaladas > {1} > Desinstalar.
{0} has to be removed by hand: Settings > Apps > Installed apps > {1} > Uninstall.	{0} hay que quitarlo a mano: Configuración > Aplicaciones > Aplicaciones instaladas > {1} > Desinstalar.
{0} has to be uninstalled by hand: Settings > Apps > Installed apps.	{0} hay que desinstalarlo a mano: Configuración > Aplicaciones > Aplicaciones instaladas.
{0} holds {1} on a {2} partition.	{0} tiene {1} en una partición {2}.
{0} hours	{0} horas
{0} hours ago	hace {0} horas
{0} install or repair is on the USB too.	La instalación o reparación de {0} también está en la USB.
{0} is almost full	{0} está casi lleno
{0} is back on.	{0} está activado otra vez.
{0} is not installed on this PC. Install the {1} app for Windows and sign in, then reopen the Duplicate Finder. Signing in on the website is not enough - the app is what puts the files on this PC.	{0} no está instalado en esta PC. Instale la aplicación {1} para Windows e inicie sesión, y vuelva a abrir el Duplicate Finder. Iniciar sesión en el sitio web no basta - la aplicación es la que pone los archivos en esta PC.
{0} is not installed on this PC. Nothing was changed.	{0} no está instalado en esta PC. No se cambió nada.
{0} is not set - nothing was deleted.	{0} no está configurado - no se borró nada.
{0} is not set up on this PC, so there was nothing to clear.	{0} no está configurado en esta PC, así que no había nada que borrar.
{0} is not signed in, so AI websites were not blocked there. Sign in to {1} first, then run this again.	{0} no tiene la sesión iniciada, así que allí no se bloquearon los sitios web de IA. Inicie sesión primero en {1} y vuelva a ejecutar esto.
{0} is not signed in, so its AI model was not deleted. Sign in to {1} first, then run this again.	{0} no tiene la sesión iniciada, así que no se borró su modelo de IA. Inicie sesión primero en {1} y vuelva a ejecutar esto.
{0} is not signed in, so nothing was changed. Sign in to {1} first, then run this again.	{0} no tiene la sesión iniciada, así que no se cambió nada. Inicie sesión primero en {1} y vuelva a ejecutar esto.
{0} is not signed in, so the Claude website was not blocked there. Sign in to {1} first, then run this again.	{0} no tiene la sesión iniciada, así que allí no se bloqueó el sitio web de Claude. Inicie sesión primero en {1} y vuelva a ejecutar esto.
{0} is not signed in. {1} Then click Check again.	{0} no tiene la sesión iniciada. {1} Después haga clic en Revisar otra vez.
{0} is open in the Microsoft Store. Click Get or Install.	{0} está abierto en Microsoft Store. Haga clic en Obtener o Instalar.
{0} is still installed. Close it and run this again, or use Settings > Apps > Installed apps.	{0} todavía está instalado. Ciérrelo y vuelva a ejecutar esto, o use Configuración > Aplicaciones > Aplicaciones instaladas.
{0} is still installed. Close it if it is open and run this again, or remove it in Settings > Apps > Installed apps.	{0} todavía está instalado. Ciérrelo si está abierto y vuelva a ejecutar esto, o quítelo en Configuración > Aplicaciones > Aplicaciones instaladas.
{0} is still off. It may be controlled by a policy or by another program.	{0} sigue desactivado. Puede que lo controle una directiva u otro programa.
{0} is still running; nothing was removed.	{0} sigue funcionando; no se quitó nada.
{0} items could not be put back.	No se pudieron volver a poner {0} elementos.
{0} items could not be removed (they may be in use). Restart the PC and run the Forced uninstaller again to finish them.	No se pudieron quitar {0} elementos (puede que estén en uso). Reinicie la PC y vuelva a ejecutar el Desinstalador forzado para terminarlos.
{0} items could not be removed, for example {1}	No se pudieron quitar {0} elementos, por ejemplo {1}
{0} location(s)	{0} ubicación(es)
{0} min left	Quedan {0} min
{0} never - overdue	{0} nunca - atrasado
{0} of these notes were removed from the Cleaning history.	Se quitaron {0} de estas notas del Historial de limpiezas.
{0} of {1}   -   {2}/s   -   running for {3}	{0} de {1}   -   {2}/s   -   funcionando desde hace {3}
{0} on the source drive is still smaller than before. To give it its space back: Disk Management, right-click {0}, Extend Volume. ({1})	{0} en el disco de origen todavía es más pequeño que antes. Para devolverle su espacio: Administración de discos, clic derecho en {0}, Extender volumen. ({1})
{0} past search(es)	{0} búsqueda(s) anteriores
{0} program(s) start with Windows:	{0} programa(s) se inician con Windows:
{0} programs	{0} programas
{0} refused	{0} rechazado
{0} refused - ignored for {1}	{0} rechazado - se ignora durante {1}
{0} refused - never scanned	{0} rechazado - nunca analizado
{0} remembered program name(s)	{0} nombre(s) de programas recordados
{0} report(s) could not be deleted. They may be open in another program.	No se pudo borrar {0} informe(s). Puede que estén abiertos en otro programa.
{0} reported exit code {1}.	{0} informó el código de salida {1}.
{0} requires administrator access.	{0} necesita acceso de administrador.
{0} selected	{0} seleccionados
{0} selected here, {1} in total	{0} seleccionados aquí, {1} en total
{0} selected task(s) finished.	Terminaron {0} tarea(s) seleccionada(s).
{0} skipped in Safe Mode.	{0} omitido en Modo seguro.
{0} task{1} finished. Your PC has been cleaned up.	Terminaron {0} tarea(s). Su PC está limpia.
{0} temporary item(s) removed.	Se quitaron {0} elemento(s) temporales.
{0} thing(s) could be improved. Nothing was changed on this PC.	Se podrían mejorar {0} cosa(s). No se cambió nada en esta PC.
{0} thing(s) need attention. Nothing was changed.	{0} cosa(s) necesitan atención. No se cambió nada.
{0} thing(s) need attention. Tick "Turn protection back on" to fix them. Nothing was changed.	{0} cosa(s) necesitan atención. Marque "Volver a activar la protección" para arreglarlas. No se cambió nada.
{0} things need attention	{0} cosas necesitan atención
{0} uninstallers in total, {1} GB	{0} desinstaladores en total, {1} GB
{0} was removed, but these could not be deleted. You can delete them yourself:	{0} se quitó, pero esto no se pudo borrar. Puede borrarlo usted mismo:
{0} was removed. Its "Reinstall" button brings it back.	{0} se quitó. Su botón "Reinstalar" lo trae de vuelta.
{0} was still not finished after {1} minutes, so the Cleaner stopped it. Restart the PC, let Windows Update finish, then run it again.	{0} todavía no había terminado después de {1} minutos, así que el Cleaner lo detuvo. Reinicie la PC, deje que Windows Update termine y vuelva a ejecutarlo.
{0} was uninstalled.	{0} se desinstaló.
{0} was uninstalled. Its "Reinstall" button brings it back.	{0} se desinstaló. Su botón "Reinstalar" lo trae de vuelta.
{0}% of its original capacity	{0} % de su capacidad original
{0}% of telemetry is turned off ({1} of {2} switches). Restart Windows so it all takes effect.	El {0} % de la telemetría está desactivada ({1} de {2} interruptores). Reinicie Windows para que todo se aplique.
{0}, {1} charge cycles	{0}, {1} ciclos de carga
{0}: getting ready…	{0}: preparándose…
{0}X  -  fast	{0}X  -  rápido
{0}X  -  gentle (the PC stays responsive)	{0}X  -  suave (la PC sigue respondiendo)
{0}X  -  very fast (every CPU thread)	{0}X  -  muy rápido (todos los hilos del procesador)
↗  Open Edge to change it	↗  Abrir Edge para cambiarlo
↗  Open Edge to change it back	↗  Abrir Edge para volver a cambiarlo
↗  Open Edge to hide it	↗  Abrir Edge para ocultarlo
↗  Open Edge to show it	↗  Abrir Edge para mostrarlo
↗  Open Word to turn off	↗  Abrir Word para desactivarlo
↗  Open Word to turn on	↗  Abrir Word para activarlo
↩  Undo last removal	↩  Deshacer la última desinstalación
↩  Undo last removal  ({0})	↩  Deshacer la última desinstalación  ({0})
↺  Turn all back on	↺  Volver a activar todo
↺  Undo all AI changes	↺  Deshacer todos los cambios de IA
↻  Check again	↻  Revisar otra vez
⇄   Clone & Backup	⇄   Clonar y respaldar
⊘   Switch On or Off AI	⊘   Activar o desactivar la IA
⌂   Dashboard	⌂   Panel principal
⌂  Back to the Cleaner	⌂  Volver al Cleaner
⌕  Check now	⌕  Revisar ahora
⏭️  PowerShell 7 - already current, kept as it is	⏭️  PowerShell 7 - ya está al día, se deja como está
⏭️  {0} - installed by its own installer, so it updates itself. Nothing to uninstall, kept current one	⏭️  {0} - instalado por su propio instalador, así que se actualiza solo. No hay nada que desinstalar, se conserva el actual
⏭️  {0} - installed from the Microsoft Store, so the Store updates it. Nothing to do	⏭️  {0} - instalado desde Microsoft Store, así que la Tienda lo actualiza. No hay nada que hacer
⏭️  {0} - newer version does not apply to this PC, kept current one	⏭️  {0} - la versión más nueva no sirve para esta PC, se conserva la actual
⏭️  {0} - not needed on this PC	⏭️  {0} - no hace falta en esta PC
⏭️  {0} - version {1} is already installed, winget just has not caught up	⏭️  {0} - la versión {1} ya está instalada, winget simplemente no se ha enterado
⏰ PowerShell 7 timed out after {0}m - skipped	⏰ PowerShell 7 se pasó de tiempo después de {0} min - omitido
⏰ {0} timed out after {1}m - skipped	⏰ {0} se pasó de tiempo después de {1} min - omitido
⏱ Check here first!  Every time, to see how long it takes	⏱ ¡Revise aquí primero!  Cada vez, para ver cuánto tarda
▤   About my PC	▤   Acerca de mi PC
▦   Check my RAM	▦   Revisar mi RAM
▰   Check my drives	▰   Revisar mis discos
▲   Back to the top	▲   Volver arriba
▲   More above	▲   Más arriba
▶  Check it	▶  Revisarla
▶  Make a new Rescue USB	▶  Hacer una nueva USB de rescate
▶  Make the Rescue USB	▶  Hacer la USB de rescate
▶  Put it back	▶  Volver a ponerlo
▶  Save the backup	▶  Guardar la copia de seguridad
▶  Start the copy	▶  Empezar la copia
▼   More below	▼   Más abajo
▼   More tools below	▼   Más herramientas abajo
◈   Speed and space	◈   Velocidad y espacio
○  Standard user session	○  Sesión de usuario normal
●  Administrator session	●  Sesión de administrador
●  Protected mode	●  Modo protegido
◐   Maintenance progress	◐   Avance del mantenimiento
◷   Cleaning history	◷   Historial de limpiezas
☐  Clear my ticks	☐  Quitar mis marcas
☑  Tick all	☑  Marcar todo
☾   Hibernate	☾   Hibernación
⚒   Fix Windows 10/11	⚒   Arreglar Windows 10/11
⚠  Broken programs	⚠  Programas dañados
⚠  SIGNS YOU OUT	⚠  CIERRA SUS SESIONES
⚡   Check power and heat	⚡   Revisar la energía y el calor
⚡  Remove quietly	⚡  Quitar en silencio
⚡  Uninstall quietly	⚡  Desinstalar en silencio
⛨   Downloading the tool...	⛨   Descargando la herramienta...
⛨   Full scan only	⛨   Solo análisis completo
⛨   Smart App Control	⛨   Control inteligente de aplicaciones
⛨   Windows Update	⛨   Windows Update
⛨   Windows repair USB	⛨   USB de reparación de Windows
✅ PowerShell 7 is now installed through winget and up to date	✅ PowerShell 7 ya está instalado mediante winget y al día
✅ no problems	✅ sin problemas
✅ {0} upgraded	✅ {0} actualizado
✓  Settings changes can be undone.   ✓  Files and passwords stay safe unless you tick them.	✓  Los cambios de ajustes se pueden deshacer.   ✓  Los archivos y las contraseñas quedan a salvo a menos que los marque.
✓  Turn back on	✓  Volver a activar
✔  Check this backup now	✔  Revisar esta copia de seguridad ahora
✔  You are all done!	✔  ¡Ya terminó todo!
✕  Turn off	✕  Desactivar
✕  Turn off all AI	✕  Desactivar toda la IA
✦   Clean my PC	✦   Limpiar mi PC
⟳  Reload uninstallers	⟳  Recargar los desinstaladores
⧉   Find duplicate files	⧉   Buscar archivos duplicados
⬅  Back to simple view	⬅  Volver a la vista sencilla
⬆  Windows updates	⬆  Actualizaciones de Windows
⭳   Update my apps	⭳   Actualizar mis aplicaciones
＋  Show all tools	＋  Ver todo
－  Show fewer tools	－  Ver menos
🎉 Done in {0}s	🎉 Listo en {0} s
💥 PowerShell 7 failed (exit code {0})	💥 PowerShell 7 falló (código de salida {0})
💥 winget not found. Install "App Installer" from the Microsoft Store.	💥 No se encontró winget. Instale "Instalador de aplicación" desde Microsoft Store.
💥 {0} could not be installed (exit code {1})	💥 No se pudo instalar {0} (código de salida {1})
💥 {0} failed (exit code {1})	💥 {0} falló (código de salida {1})
💥 {0} problems	💥 {0} problemas
💪  Forced uninstaller	💪  Desinstalador forzado
📁  Remove from a folder	📁  Quitar desde una carpeta
📄  Properties	📄  Propiedades
📦 {0} packages to upgrade:	📦 {0} paquetes para actualizar:
🔄  Refresh the list	🔄  Actualizar la lista
🔎 Checking for upgrades...	🔎 Buscando actualizaciones...
🔑  Activate this product	🔑  Activar este producto
🔔  Allow Wand pop-ups	🔔  Permitir las ventanas emergentes de Wand
🔕  Stop Wand pop-ups	🔕  Detener las ventanas emergentes de Wand
🔧  Show advanced options	🔧  Mostrar opciones avanzadas
🗑  Remove selected programs	🗑  Quitar los programas seleccionados
🗑  Uninstall	🗑  Desinstalar
🗑  Uninstall all AI	🗑  Desinstalar toda la IA
🗑  Uninstall completely	🗑  Desinstalar por completo
😎 Everything is already up to date!	😎 ¡Todo ya está al día!
🛠  Advanced removal	🛠  Desinstalación avanzada
🧰 {0} is not installed - installing it...	🧰 {0} no está instalado - instalándolo...
🧰 {0} was not installed through winget - bringing it under winget...	🧰 {0} no se instaló mediante winget - pasándolo a winget...
🧹  Remove tracked install	🧹  Quitar la instalación con seguimiento
🪟  Windows Store apps	🪟  Aplicaciones de la Tienda Windows
'@
try { if (-not ('DRDirect.MsgBox' -as [type])) { Add-Type -ReferencedAssemblies 'PresentationFramework', 'PresentationCore', 'WindowsBase', 'System.Xaml' -TypeDefinition $script:DRMsgBoxCode -ErrorAction Stop } } catch { }
function Get-DRLanguageSaved {
    try { return [string](Get-ItemProperty -LiteralPath 'HKCU:\Software\DRDirect\PC Cleaner' -Name 'Language' -ErrorAction Stop).Language } catch { return $null }
}
$script:DROrigCulture = [Threading.Thread]::CurrentThread.CurrentCulture
$script:DROrigUICulture = [Threading.Thread]::CurrentThread.CurrentUICulture
function Set-DRCultureFor($French) {
    # dates and numbers follow the chosen language too (this PC's own settings when they already match)
    # $French: $true / $false, or a language code: 'en', 'fr' or 'es' (Spanish, Dec 2026).
    try {
        $want = if ($French -is [string]) { $French } elseif ($French) { 'fr' } else { 'en' }
        $esCulture = $null
        if ($want -eq 'es') { foreach ($n in 'es-CU', 'es-419', 'es-MX', 'es-ES') { try { $esCulture = [Globalization.CultureInfo]::GetCultureInfo($n); break } catch { } } }
        $c = if ($script:DROrigCulture.TwoLetterISOLanguageName -eq $want) { $script:DROrigCulture } elseif ($want -eq 'es' -and $esCulture) { $esCulture } elseif ($want -eq 'fr') { [Globalization.CultureInfo]::GetCultureInfo('fr-CA') } else { [Globalization.CultureInfo]::GetCultureInfo('en-CA') }
        $u = if ($script:DROrigUICulture.TwoLetterISOLanguageName -eq $want) { $script:DROrigUICulture } else { $c }
        [Threading.Thread]::CurrentThread.CurrentCulture = $c
        [Threading.Thread]::CurrentThread.CurrentUICulture = $u
    } catch { }
}
function Set-DRLanguage([bool]$French, [switch]$Save) {
    if (-not ('DRDirect.Lang' -as [type])) { return }
    Set-DRCultureFor $French
    [DRDirect.Lang]::Set($French)
    if ($Save) {
        try {
            $k = 'HKCU:\Software\DRDirect\PC Cleaner'
            if (-not (Test-Path -LiteralPath $k)) { New-Item -Path $k -Force | Out-Null }
            Set-ItemProperty -LiteralPath $k -Name 'Language' -Value $(if ($French) { 'fr' } else { 'en' })
        } catch { }
    }
}
try {
    if (-not ('DRDirect.Lang' -as [type])) { Add-Type -ReferencedAssemblies 'PresentationFramework', 'PresentationCore', 'WindowsBase', 'System.Xaml' -TypeDefinition $script:DRLangCode -ErrorAction Stop }
    [DRDirect.Lang]::Load($script:DRLangData)
    [DRDirect.Lang]::LoadEs($script:DRLangDataEs)
    [DRDirect.MsgBox]::Tr = [Delegate]::CreateDelegate([Func[string, string]], [DRDirect.Lang].GetMethod('T'))
    $drSavedLang = Get-DRLanguageSaved
    # before anyone has chosen: French when Windows' language or its date and number format is French
    $drFrench = if ($drSavedLang) { $drSavedLang -eq 'fr' } else { ([Globalization.CultureInfo]::InstalledUICulture.TwoLetterISOLanguageName -eq 'fr') -or ($script:DROrigCulture.TwoLetterISOLanguageName -eq 'fr') -or ($script:DROrigUICulture.TwoLetterISOLanguageName -eq 'fr') }
    if ($script:DRLangOff) { $drFrench = $false }
    # Spanish only when someone chose it in the Cleaner (Dec 2026).
    $drCode = if ($drSavedLang -eq 'es' -and -not $script:DRLangOff) { 'es' } elseif ($drFrench) { 'fr' } else { 'en' }
    [DRDirect.Lang]::French = ($drCode -eq 'fr')
    [DRDirect.Lang]::Spanish = ($drCode -eq 'es')
    Set-DRCultureFor $drCode
    [DRDirect.Lang]::Hook()
} catch {
    # The Cleaner carries on in English; the reason is kept for DRDirect, and shown in test mode.
    $script:DRLangError = $_.Exception.Message
    try {
        $ld = Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Logs'
        if (-not (Test-Path -LiteralPath $ld)) { New-Item -ItemType Directory -Path $ld -Force | Out-Null }
        Set-Content -LiteralPath (Join-Path $ld 'language-error.txt') -Value ((Get-Date).ToString('yyyy-MM-dd HH:mm:ss') + "`r`n" + ($_ | Out-String)) -Encoding UTF8
    } catch { }
    if ($script:DRLangShowErr) { try { [System.Windows.MessageBox]::Show("French / English could not start:`n`n$($script:DRLangError)", 'DRDirect Duplicate Finder - test mode') | Out-Null } catch { } }
}


# Two paths can be names for one file (hard links). Windows does this heavily in
# WinSxS. Those are not duplicates - the bytes exist once, so removing a name
# frees nothing. This asks Windows for the underlying file record.
if (-not ('DRD.FileId' -as [type])) {
    $linkCs = @'
using System;
using System.Runtime.InteropServices;

namespace DRD {
    public static class FileId {
        [StructLayout(LayoutKind.Sequential)]
        private struct BY_HANDLE_FILE_INFORMATION {
            public uint FileAttributes;
            public System.Runtime.InteropServices.ComTypes.FILETIME CreationTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastAccessTime;
            public System.Runtime.InteropServices.ComTypes.FILETIME LastWriteTime;
            public uint VolumeSerialNumber;
            public uint FileSizeHigh;
            public uint FileSizeLow;
            public uint NumberOfLinks;
            public uint FileIndexHigh;
            public uint FileIndexLow;
        }

        [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        private static extern IntPtr CreateFileW(string lpFileName, uint dwDesiredAccess,
            uint dwShareMode, IntPtr lpSecurityAttributes, uint dwCreationDisposition,
            uint dwFlagsAndAttributes, IntPtr hTemplateFile);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool GetFileInformationByHandle(IntPtr hFile,
            out BY_HANDLE_FILE_INFORMATION lpFileInformation);

        [DllImport("kernel32.dll", SetLastError = true)]
        private static extern bool CloseHandle(IntPtr hObject);

        // "volumeSerial:fileIndex" - equal strings mean the same bytes on disk.
        public static string Get(string path) {
            IntPtr h = CreateFileW(path, 0x80, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
            if (h == new IntPtr(-1)) { return ""; }
            try {
                BY_HANDLE_FILE_INFORMATION info;
                if (!GetFileInformationByHandle(h, out info)) { return ""; }
                return info.VolumeSerialNumber.ToString("X8") + ":"
                     + info.FileIndexHigh.ToString("X8") + info.FileIndexLow.ToString("X8");
            } finally {
                CloseHandle(h);
            }
        }
    }
}
'@
    Add-Type -TypeDefinition $linkCs -Language CSharp
}

# ---------------------------------------------------------------- models

if (-not ('DRD.DupFile' -as [type])) {
    $csharp = @'
using System;
using System.Collections.ObjectModel;
using System.ComponentModel;

namespace DRD {
    public class DupFile : INotifyPropertyChanged {
        public event PropertyChangedEventHandler PropertyChanged;
        void Raise(string n) {
            var h = PropertyChanged;
            if (h != null) h(this, new PropertyChangedEventArgs(n));
        }

        public string FullPath { get; set; }
        public string FileName { get; set; }
        public string Folder   { get; set; }
        public string SizeText { get; set; }
        public string Modified { get; set; }
        public long   Size     { get; set; }
        public bool   IsKeeper { get; set; }

        // Red and moving means it is going. Green and still means it is safe.
        public string RoleText {
            get {
                if (_removed) return "REMOVED";
                if (IsKeeper) return "KEEP THIS ONE";
                return _selected ? "EXACT DUPLICATE" : "SAFE - KEEPING";
            }
        }

        bool _selected;
        public bool IsSelected {
            get { return _selected; }
            set { if (_selected != value) { _selected = value; Raise("IsSelected"); Raise("RoleText"); } }
        }

        bool _removed;
        public bool IsRemoved {
            get { return _removed; }
            set {
                if (_removed != value) {
                    _removed = value;
                    Raise("IsRemoved"); Raise("RowNote"); Raise("RoleText");
                }
            }
        }

        string _note = "";
        public string RowNote {
            get { return _removed ? "Moved to Recycle Bin" : _note; }
            set { _note = value; Raise("RowNote"); }
        }
    }

    public class DupGroup {
        public string HeaderText { get; set; }
        public string SizeText   { get; set; }
        public string WasteText  { get; set; }
        public string HashText   { get; set; }
        public string KindText   { get; set; }
        public long   Waste      { get; set; }

        // All copies in a set are identical, so one preview describes them all.
        public object Preview    { get; set; }
        public bool   HasPreview { get; set; }
        public string NoPreviewGlyph { get; set; }
        public ObservableCollection<DupFile> Files { get; set; }
        public DupGroup() { Files = new ObservableCollection<DupFile>(); }
    }
}
'@
    Add-Type -TypeDefinition $csharp
}

if (-not ('DRD.Thumbs' -as [type])) {
    # Windows' own thumbnail service - the same picture Explorer shows.
    # Covers video frames, PDF first pages and document previews, and falls
    # back to the file-type icon when no thumbnail exists.
    $shell = @'
using System;
using System.Runtime.InteropServices;

namespace DRD {
    public static class Thumbs {
        [StructLayout(LayoutKind.Sequential)]
        struct SIZE { public int cx; public int cy; }

        [ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"),
         InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
        interface IShellItemImageFactory {
            void GetImage(SIZE size, int flags, out IntPtr phbm);
        }

        [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
        static extern void SHCreateItemFromParsingName(
            string path, IntPtr pbc, ref Guid riid,
            [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory ppv);

        [DllImport("gdi32.dll")]
        public static extern bool DeleteObject(IntPtr hObject);

        // RESIZETOFIT, and allow an icon when the file has no real thumbnail.
        const int SIIGBF_RESIZETOFIT = 0x00;

        public static IntPtr GetBitmap(string path, int size) {
            var iid = new Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b");
            IShellItemImageFactory factory;
            SHCreateItemFromParsingName(path, IntPtr.Zero, ref iid, out factory);
            var sz = new SIZE { cx = size, cy = size };
            IntPtr hbm;
            factory.GetImage(sz, SIIGBF_RESIZETOFIT, out hbm);
            Marshal.ReleaseComObject(factory);
            return hbm;
        }
    }
}
'@
    Add-Type -TypeDefinition $shell
}

# ---------------------------------------------------------------- helpers

$script:DRProgramFolderCache = @{}

function Test-ProtectedPath {
    # Same rule as the scanner, enforced again at the point of deletion so a
    # Windows-owned file can never be removed even if it reaches the list.
    param([string]$Path)

    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    # The account's own registry files sit loose in the root of the user folder,
    # where no folder rule catches them. Windows holds them open, and several are
    # byte-identical, so they surfaced as duplicates and failed with File In Use.
    $name = [System.IO.Path]::GetFileName($Path)
    if ($name -match '(?i)^(ntuser\.(dat|ini|pol)|usrclass\.dat|desktop\.ini)') { return $true }
    if ($name -match '(?i)\.(regtrans-ms|blf)$') { return $true }
    $full = $Path.TrimEnd('\') + '\'

    $roots = @(
        $env:SystemRoot,
        ${env:ProgramFiles},
        ${env:ProgramFiles(x86)},
        $env:ProgramData,
        (Join-Path $env:SystemDrive 'Recovery'),
        (Join-Path $env:SystemDrive '$Recycle.Bin'),
        (Join-Path $env:SystemDrive 'System Volume Information')
    )

    foreach ($r in $roots) {
        if ([string]::IsNullOrWhiteSpace($r)) { continue }
        if ($full.StartsWith($r.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
    }

    # These exist on EVERY volume, not just the system drive.
    if ($full -match '(?i)\\\$Recycle\.Bin\\') { return $true }
    if ($full -match '(?i)\\System Volume Information\\') { return $true }
    if ($full -match '(?i)^[A-Z]:\\Recovery\\') { return $true }
    if ($full -match '(?i)^[A-Z]:\\Config\.Msi\\') { return $true }

    # Folders where software manages its own files. The bytes may match, but
    # each copy is expected at its own path - removing one breaks the app,
    # the repo, or the game install. Not the user's loose files.
    $appFolders = @(
        'AppData', 'node_modules', '.git', '.svn', '.hg',
        '__pycache__', 'site-packages', 'steamapps', 'Windows.old',
        '$WinREAgent', 'WpSystem', 'Package Cache', 'WindowsApps',
        'My Games', 'Saved Games', 'WindowsPowerShell', 'PowerShell'
    )
    foreach ($seg in $appFolders) {
        if ($full -like "*\$seg\*") { return $true }
    }
    # A folder or file named with a leading dot (.claude, .vscode, .npmrc) is
    # where a program keeps its own settings, never the person's loose files.
    if ($full -match '\\\.[^\\.][^\\]*\\') { return $true }

    # Programs need their own files at their own paths. A matching .dll or .exe
    # elsewhere does not make this copy spare - removing it breaks the program.
    $programExts = @('.exe', '.dll', '.sys', '.ocx', '.drv', '.cpl', '.scr', '.com', '.efi',
        '.msi', '.msp', '.msix', '.appx', '.mui', '.winmd', '.node', '.pyd', '.jar',
        '.bat', '.cmd', '.ps1', '.psm1', '.psd1', '.vbs', '.ini', '.cfg', '.config')
    $leaf = [System.IO.Path]::GetExtension($Path.TrimEnd(''))
    if ($leaf -and $programExts -contains $leaf.ToLowerInvariant()) { return $true }

    # A folder holding a program (.exe) beside its libraries (.dll) is an app,
    # installed or portable, wherever it lives. A folder with a .git folder at
    # its top is a code project, where every source file is needed at its own
    # path. Either way the same goes for every folder beneath it - nothing
    # inside belongs to the person's loose files.
    $dir = if ([System.IO.Directory]::Exists($Path)) { $Path.TrimEnd('') } else { [System.IO.Path]::GetDirectoryName($Path.TrimEnd('')) }
    while (-not [string]::IsNullOrWhiteSpace($dir)) {
        if (-not $script:DRProgramFolderCache.ContainsKey($dir)) {
            $isApp = $false
            # The person's own folders hold whatever they put there - a setup .exe
            # in Downloads, NTUSER.DAT in the profile. They are never an app folder.
            $personal = @($env:USERPROFILE, $env:PUBLIC, (Join-Path $env:USERPROFILE 'Downloads'),
                [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments'),
                [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyMusic'),
                [Environment]::GetFolderPath('MyVideos'), $env:OneDrive) |
                Where-Object { $_ } | ForEach-Object { $_.TrimEnd('') }
            if ($dir.Length -gt 3 -and $personal -notcontains $dir) { try {
                $isApp = [System.IO.Directory]::Exists([System.IO.Path]::Combine($dir, '.git')) -or
                         [System.IO.File]::Exists([System.IO.Path]::Combine($dir, '.git'))
                if (-not $isApp -and [System.IO.Directory]::EnumerateFiles($dir, '*.exe').GetEnumerator().MoveNext()) {
                    # A program beside its libraries or its own settings and data is a
                    # portable app. An .exe on its own (a setup in Downloads) is not.
                    foreach ($mark in '*.dll', '*.ini', '*.cfg', '*.config', '*.dat', '*.json', '*.xml') {
                        foreach ($hit in [System.IO.Directory]::EnumerateFiles($dir, $mark)) {
                            # desktop.ini is only the folder's icon and view settings
                            if ([System.IO.Path]::GetFileName($hit) -ne 'desktop.ini') { $isApp = $true; break }
                        }
                        if ($isApp) { break }
                    }
                }
            } catch { } }
            $script:DRProgramFolderCache[$dir] = $isApp
        }
        if ($script:DRProgramFolderCache[$dir]) { return $true }
        $dir = [System.IO.Path]::GetDirectoryName($dir)
    }

    return $false
}

function Get-SizeUnit {
    # Picks the unit for a final total once, so a count-up animation can hold it.
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return @{ Divisor = 1TB; Format = '{0:N2} TB' } }
    if ($Bytes -ge 1GB) { return @{ Divisor = 1GB; Format = '{0:N2} GB' } }
    if ($Bytes -ge 1MB) { return @{ Divisor = 1MB; Format = '{0:N1} MB' } }
    if ($Bytes -ge 1KB) { return @{ Divisor = 1KB; Format = '{0:N0} KB' } }
    return @{ Divisor = 1; Format = '{0:N0} bytes' }
}

function Format-Size {
    param([double]$Bytes)
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N2} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N1} MB' -f ($Bytes / 1MB)) }
    if ($Bytes -ge 1KB) { return ('{0:N0} KB' -f ($Bytes / 1KB)) }
    return ('{0:N0} bytes' -f $Bytes)
}

# ---------------------------------------------------------------- scan job

function Get-DRCloudServices {
    <#
        .SYNOPSIS
            The cloud folders that actually exist on this PC, by service name.
        .DESCRIPTION
            One entry per service, each holding every folder found for it. Used
            for the shortcuts in the folder picker and for deciding which
            online-only files a scan is allowed to pull down.
    #>
    $known = [ordered]@{
        'iCloud'        = @('iCloudDrive', 'iCloud Drive', 'iCloudPhotos', 'iCloud Photos', 'Pictures\iCloud Photos')
        'Google Drive'  = @('Google Drive', 'My Drive')
        'OneDrive'      = @()
        'Dropbox'       = @('Dropbox')
        'MEGA'          = @('MEGA', 'MEGAsync')
        'Box'           = @('Box', 'Box Sync')
        'pCloud'        = @('pCloud Drive', 'pCloudDrive')
        'Sync'          = @('Sync')
        'Nextcloud'     = @('Nextcloud')
        'Proton Drive'  = @('Proton Drive', 'ProtonDrive')
        'Tresorit'      = @('Tresorit')
        'Creative Cloud'= @('Creative Cloud Files')
        'Amazon Drive'  = @('Amazon Drive')
        'Yandex Disk'   = @('YandexDisk', 'Yandex.Disk')
        'Jottacloud'    = @('Jottacloud')
        'Icedrive'      = @('Icedrive')
        'Koofr'         = @('Koofr')
        'IDrive'        = @('IDrive-Sync')
        'MediaFire'     = @('MediaFire')
        'SpiderOak'     = @('SpiderOak Hive')
    }

    $found = [ordered]@{}
    function Add-Found {
        param($Name, $Path)
        if (-not $Path) { return }
        try { if (-not (Test-Path -LiteralPath $Path)) { return } } catch { return }
        if (-not $found.Contains($Name)) { $found[$Name] = New-Object System.Collections.Generic.List[string] }
        $full = try { (Resolve-Path -LiteralPath $Path -ErrorAction Stop).Path } catch { $Path }
        if (-not $found[$Name].Contains($full)) { $found[$Name].Add($full) }
    }

    # OneDrive publishes its own locations; personal and work are separate folders.
    foreach ($v in @($env:OneDrive, $env:OneDriveConsumer)) { Add-Found 'OneDrive' $v }
    Add-Found 'OneDrive for Business' $env:OneDriveCommercial

    foreach ($name in $known.Keys) {
        foreach ($leaf in $known[$name]) { Add-Found $name (Join-Path $env:USERPROFILE $leaf) }
    }

    # Some clients mount a virtual drive instead of a folder in the profile.
    try {
        foreach ($disk in @(Get-CimInstance Win32_LogicalDisk -ErrorAction Stop)) {
            $label = [string]$disk.VolumeName
            if ([string]::IsNullOrWhiteSpace($label)) { continue }
            foreach ($name in $known.Keys) {
                if ($label -like ("*" + $name + "*")) {
                    Add-Found $name ($disk.DeviceID + [IO.Path]::DirectorySeparatorChar)
                }
            }
        }
    } catch { }

    return $found
}

$ScanScript = {
    param($Roots, $MinBytes, $IncludeSub, $CloudRoots, $Exts, $State)

    # OneDrive / cloud "online-only" files are placeholders - the bytes are not
    # on this PC. Reading one forces a full download, so they are left alone
    # unless you explicitly ask for them.
    function Test-CloudPlaceholder {
        param($File)
        $a = [int]$File.Attributes
        $offline = 0x1000      # FILE_ATTRIBUTE_OFFLINE
        $recallOpen = 0x40000    # FILE_ATTRIBUTE_RECALL_ON_OPEN
        $recallData = 0x400000   # FILE_ATTRIBUTE_RECALL_ON_DATA_ACCESS
        $reparse = 0x400       # FILE_ATTRIBUTE_REPARSE_POINT
        return (($a -band ($offline -bor $recallOpen -bor $recallData -bor $reparse)) -ne 0)
    }

    function Get-Sha256 {
        param([string]$Path)
        $sha = [System.Security.Cryptography.SHA256]::Create()
        $fs = $null
        try {
            $fs = [System.IO.File]::Open($Path, 'Open', 'Read', 'ReadWrite')
            return [BitConverter]::ToString($sha.ComputeHash($fs)).Replace('-', '')
        } finally {
            if ($fs) { $fs.Dispose() }
            $sha.Dispose()
        }
    }

    function Test-SameBytes {
        param([string]$A, [string]$B)
        $fa = $null; $fb = $null
        try {
            $fa = [System.IO.File]::Open($A, 'Open', 'Read', 'ReadWrite')
            $fb = [System.IO.File]::Open($B, 'Open', 'Read', 'ReadWrite')
            if ($fa.Length -ne $fb.Length) { return $false }
            $size = 65536
            $ba = New-Object byte[] $size
            $bb = New-Object byte[] $size
            while ($true) {
                $ra = $fa.Read($ba, 0, $size)
                $null = $fb.Read($bb, 0, $size)
                if ($ra -eq 0) { return $true }
                for ($i = 0; $i -lt $ra; $i++) {
                    if ($ba[$i] -ne $bb[$i]) { return $false }
                }
            }
        } catch {
            return $false
        } finally {
            if ($fa) { $fa.Dispose() }
            if ($fb) { $fb.Dispose() }
        }
    }

    $programFolderCache = @{}

    function Test-ProtectedPath {
        # Windows-owned locations. Files here are not the user's to remove, and the
        # component store (WinSxS) in particular backs Windows servicing - deleting
        # from it can break Windows Update even when the bytes match a user file.
        param([string]$Path)

        if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
        # The account's own registry files sit loose in the root of the user folder,
        # where no folder rule catches them. Windows holds them open, and several are
        # byte-identical, so they surfaced as duplicates and failed with File In Use.
        $name = [System.IO.Path]::GetFileName($Path)
        if ($name -match '(?i)^(ntuser\.(dat|ini|pol)|usrclass\.dat|desktop\.ini)') { return $true }
        if ($name -match '(?i)\.(regtrans-ms|blf)$') { return $true }
        $full = $Path.TrimEnd('\') + '\'

        $roots = @(
            $env:SystemRoot,
            ${env:ProgramFiles},
            ${env:ProgramFiles(x86)},
            $env:ProgramData,
            (Join-Path $env:SystemDrive 'Recovery'),
            (Join-Path $env:SystemDrive '$Recycle.Bin'),
            (Join-Path $env:SystemDrive 'System Volume Information')
        )

        foreach ($r in $roots) {
            if ([string]::IsNullOrWhiteSpace($r)) { continue }
            if ($full.StartsWith($r.TrimEnd('\') + '\', [StringComparison]::OrdinalIgnoreCase)) { return $true }
        }

        # These exist on EVERY volume, not just the system drive, so match them
        # wherever they appear - D:\$Recycle.Bin is no more deletable than C:\.
        if ($full -match '(?i)\\\$Recycle\.Bin\\') { return $true }
        if ($full -match '(?i)\\System Volume Information\\') { return $true }
        if ($full -match '(?i)^[A-Z]:\\Recovery\\') { return $true }
        if ($full -match '(?i)^[A-Z]:\\Config\.Msi\\') { return $true }

        # Folders where software manages its own files. The bytes may match, but
        # each copy is expected at its own path - removing one breaks the app,
        # the repo, or the game install. Not the user's loose files.
        $appFolders = @(
            'AppData', 'node_modules', '.git', '.svn', '.hg',
            '__pycache__', 'site-packages', 'steamapps', 'Windows.old',
            '$WinREAgent', 'WpSystem', 'Package Cache', 'WindowsApps',
            'My Games', 'Saved Games', 'WindowsPowerShell', 'PowerShell'
        )
        foreach ($seg in $appFolders) {
            if ($full -like "*\$seg\*") { return $true }
        }
        # A folder or file named with a leading dot (.claude, .vscode, .npmrc) is
        # where a program keeps its own settings, never the person's loose files.
        if ($full -match '\\\.[^\\.][^\\]*\\') { return $true }

        # Programs need their own files at their own paths. A matching .dll or .exe
        # elsewhere does not make this copy spare - removing it breaks the program.
        $programExts = @('.exe', '.dll', '.sys', '.ocx', '.drv', '.cpl', '.scr', '.com', '.efi',
            '.msi', '.msp', '.msix', '.appx', '.mui', '.winmd', '.node', '.pyd', '.jar',
            '.bat', '.cmd', '.ps1', '.psm1', '.psd1', '.vbs', '.ini', '.cfg', '.config')
        $leaf = [System.IO.Path]::GetExtension($Path.TrimEnd(''))
        if ($leaf -and $programExts -contains $leaf.ToLowerInvariant()) { return $true }

        # A folder holding a program (.exe) beside its libraries (.dll) is an app,
        # installed or portable, wherever it lives. A folder with a .git folder at
        # its top is a code project, where every source file is needed at its own
        # path. Either way the same goes for every folder beneath it - nothing
        # inside belongs to the person's loose files.
        $dir = if ([System.IO.Directory]::Exists($Path)) { $Path.TrimEnd('') } else { [System.IO.Path]::GetDirectoryName($Path.TrimEnd('')) }
        while (-not [string]::IsNullOrWhiteSpace($dir)) {
            if (-not $programFolderCache.ContainsKey($dir)) {
                $isApp = $false
                # The person's own folders hold whatever they put there - a setup .exe
                # in Downloads, NTUSER.DAT in the profile. They are never an app folder.
                $personal = @($env:USERPROFILE, $env:PUBLIC, (Join-Path $env:USERPROFILE 'Downloads'),
                    [Environment]::GetFolderPath('Desktop'), [Environment]::GetFolderPath('MyDocuments'),
                    [Environment]::GetFolderPath('MyPictures'), [Environment]::GetFolderPath('MyMusic'),
                    [Environment]::GetFolderPath('MyVideos'), $env:OneDrive) |
                    Where-Object { $_ } | ForEach-Object { $_.TrimEnd('') }
                if ($dir.Length -gt 3 -and $personal -notcontains $dir) { try {
                    $isApp = [System.IO.Directory]::Exists([System.IO.Path]::Combine($dir, '.git')) -or
                             [System.IO.File]::Exists([System.IO.Path]::Combine($dir, '.git'))
                    if (-not $isApp -and [System.IO.Directory]::EnumerateFiles($dir, '*.exe').GetEnumerator().MoveNext()) {
                        # A program beside its libraries or its own settings and data is a
                        # portable app. An .exe on its own (a setup in Downloads) is not.
                        foreach ($mark in '*.dll', '*.ini', '*.cfg', '*.config', '*.dat', '*.json', '*.xml') {
                            foreach ($hit in [System.IO.Directory]::EnumerateFiles($dir, $mark)) {
                                # desktop.ini is only the folder's icon and view settings
                                if ([System.IO.Path]::GetFileName($hit) -ne 'desktop.ini') { $isApp = $true; break }
                            }
                            if ($isApp) { break }
                        }
                    }
                } catch { } }
                $programFolderCache[$dir] = $isApp
            }
            if ($programFolderCache[$dir]) { return $true }
            $dir = [System.IO.Path]::GetDirectoryName($dir)
        }

        return $false
    }

    try {
        $State['Status'] = 'Listing files...'
        $files = New-Object System.Collections.Generic.List[System.IO.FileInfo]

        foreach ($root in $Roots) {
            if (-not (Test-Path -LiteralPath $root)) { continue }
            if (Test-ProtectedPath $root) {
                $State['ProtectedSkipped'] = [int]$State['ProtectedSkipped'] + 1
                continue
            }
            $stack = New-Object System.Collections.Generic.Stack[string]
            $stack.Push($root)
            while ($stack.Count -gt 0) {
                if ($State['Cancel']) { return }
                $dir = $stack.Pop()
                try {
                    $di = New-Object System.IO.DirectoryInfo $dir
                    foreach ($f in $di.EnumerateFiles()) {
                        if ($f.Length -lt $MinBytes) { continue }
                        if (Test-ProtectedPath $f.FullName) {
                            $State['ProtectedSkipped'] = [int]$State['ProtectedSkipped'] + 1
                            continue
                        }
                        # empty filter means every type
                        if ($Exts -and $Exts.Count -gt 0 -and -not $Exts.Contains($f.Extension.ToLowerInvariant())) { continue }
                        if (Test-CloudPlaceholder $f) {
                            $State['CloudSkipped'] = [int]$State['CloudSkipped'] + 1
                            # Only pull a file down if its own service was ticked.
                            # Anything not under a ticked folder stays untouched.
                            $allowed = $false
                            if ($CloudRoots) {
                                foreach ($cr in $CloudRoots) {
                                    if ($f.FullName.StartsWith($cr, [StringComparison]::OrdinalIgnoreCase)) { $allowed = $true; break }
                                }
                            }
                            if (-not $allowed) { continue }
                        }
                        $files.Add($f)
                    }
                    if ($IncludeSub) {
                        foreach ($sd in $di.EnumerateDirectories()) {
                            if ($sd.Attributes -band [System.IO.FileAttributes]::ReparsePoint) { continue }
                            if (Test-ProtectedPath $sd.FullName) { continue }
                            $stack.Push($sd.FullName)
                        }
                    }
                } catch { }
                $State['Status'] = "Listing files... $($files.Count) found"
            }
        }

        # Stage 1 - two files can only be identical if they are the same size.
        $bySize = @{}
        foreach ($f in $files) {
            $len = $f.Length
            if (-not $bySize.ContainsKey($len)) {
                $bySize[$len] = New-Object System.Collections.Generic.List[System.IO.FileInfo]
            }
            $bySize[$len].Add($f)
        }

        $candidateSizes = @($bySize.Keys | Where-Object { $bySize[$_].Count -gt 1 })
        $totalToHash = 0
        foreach ($k in $candidateSizes) { $totalToHash += $bySize[$k].Count }

        $State['Total'] = $totalToHash
        $State['Progress'] = 0
        $State['Status'] = "Comparing $totalToHash possible matches..."

        $results = New-Object System.Collections.Generic.List[object]

        foreach ($size in ($candidateSizes | Sort-Object -Descending)) {
            if ($State['Cancel']) { break }

            # Stage 2 - identical content means an identical SHA-256.
            $byHash = @{}
            foreach ($f in $bySize[$size]) {
                if ($State['Cancel']) { break }
                $State['Progress'] = [int]$State['Progress'] + 1
                $State['Status'] = "Verifying: $($f.Name)"
                try { $h = Get-Sha256 -Path $f.FullName } catch { continue }
                if (-not $byHash.ContainsKey($h)) {
                    $byHash[$h] = New-Object System.Collections.Generic.List[System.IO.FileInfo]
                }
                $byHash[$h].Add($f)
            }

            foreach ($h in $byHash.Keys) {
                $set = $byHash[$h]
                if ($set.Count -lt 2) { continue }

                # Stage 3 - prove it byte-for-byte before calling it a duplicate.
                $keeper = $set | Sort-Object CreationTimeUtc, { $_.FullName.Length } | Select-Object -First 1
                $confirmed = New-Object System.Collections.Generic.List[System.IO.FileInfo]
                $confirmed.Add($keeper)
                $keeperId = ''
                try { $keeperId = [DRD.FileId]::Get($keeper.FullName) } catch { }
                foreach ($f in $set) {
                    if ($f.FullName -eq $keeper.FullName) { continue }

                    # A hard link is the same bytes under another name - deleting it
                    # frees nothing, so it is not a duplicate worth listing.
                    if ($keeperId) {
                        $fid = ''
                        try { $fid = [DRD.FileId]::Get($f.FullName) } catch { }
                        if ($fid -and $fid -eq $keeperId) {
                            $State['LinkSkipped'] = [int]$State['LinkSkipped'] + 1
                            continue
                        }
                    }

                    if (Test-SameBytes -A $keeper.FullName -B $f.FullName) { $confirmed.Add($f) }
                }
                if ($confirmed.Count -lt 2) { continue }

                $results.Add([pscustomobject]@{
                        Hash   = $h
                        Size   = [long]$size
                        Files  = @($confirmed)
                        Keeper = $keeper.FullName
                    })
            }
        }

        $State['Results'] = $results
    } catch {
        $State['Error'] = $_.Exception.Message
    } finally {
        $State['Done'] = $true
    }
}

if ($ScanOnly) {
    # Headless run - used by tests and by anyone who just wants the list.
    $st = [hashtable]::Synchronized(@{ Cancel = $false; Done = $false; Progress = 0; Total = 0 })
    & $ScanScript @($StartFolder) 1KB $true $false $null $st
    if ($st['Error']) { throw $st['Error'] }
    foreach ($r in $st['Results']) {
        Write-Host ("SET  {0} copies  {1}  keep={2}" -f $r.Files.Count, (Format-Size $r.Size), $r.Keeper)
        foreach ($f in $r.Files) {
            $tag = if ($f.FullName -eq $r.Keeper) { 'KEEP     ' } else { 'DUPLICATE' }
            Write-Host ("     {0} {1}" -f $tag, $f.FullName)
        }
    }
    $found = $st['Results']
    $setCount = if ($null -eq $found) { 0 } else { $found.Count }
    Write-Host "TOTAL SETS: $setCount"
    return
}

# ---------------------------------------------------------------- ui

$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DRDirect Duplicate Finder" Width="960" Height="640"
        MinWidth="820" MinHeight="540"
        WindowStartupLocation="CenterScreen"
        FontFamily="Segoe UI" FontSize="15" TextOptions.TextFormattingMode="Ideal">
  <Window.Background>
    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#30333E" Offset="0"/>
      <GradientStop Color="#050608" Offset="1"/>
    </LinearGradientBrush>
  </Window.Background>
  <Window.Resources>
    <DropShadowEffect x:Key="DR3DButton" Color="#000000" Direction="270" ShadowDepth="8" BlurRadius="16" Opacity="0.7"/><Visibility x:Key="DR3DParts">Visible</Visibility>
    <!-- Every button lifts on hover and presses in on click. -->
    <Style x:Key="Btn" TargetType="Button"><Setter Property="Effect" Value="{DynamicResource DR3DButton}"/>
      <Setter Property="Background"><Setter.Value><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#FFE58A" Offset="0"/><GradientStop Color="#F2C24A" Offset="0.45"/><GradientStop Color="#C98A1B" Offset="1"/></LinearGradientBrush></Setter.Value></Setter>
      <Setter Property="Foreground" Value="#1A1204"/>
      <Setter Property="BorderThickness" Value="0"/>
      <Setter Property="Padding" Value="18,9"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform>
                <ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/>
              </Grid.RenderTransform>

              <Border CornerRadius="6" Margin="0,8,0,-8" IsHitTestVisible="False" Visibility="{DynamicResource DR3DParts}"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,0"><GradientStop Color="#E0AA32" Offset="0"/><GradientStop Color="#FFE07A" Offset="0.16"/><GradientStop Color="#E3A836" Offset="0.34"/><GradientStop Color="#FFF0B0" Offset="0.5"/><GradientStop Color="#E3A836" Offset="0.66"/><GradientStop Color="#FFE07A" Offset="0.84"/><GradientStop Color="#E0AA32" Offset="1"/></LinearGradientBrush></Border.Background></Border>
              <Border x:Name="shade" CornerRadius="6" Background="Black" Opacity="0"
                      Margin="0,2,0,-2" IsHitTestVisible="False"/>
              <Border x:Name="b" CornerRadius="6" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                      Padding="{TemplateBinding Padding}">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
              <Border CornerRadius="6" IsHitTestVisible="False" Visibility="{DynamicResource DR3DParts}" BorderThickness="0,0,0,4" BorderBrush="#55000000"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#40FFFFFF" Offset="0"/><GradientStop Color="#00FFFFFF" Offset="0.55"/></LinearGradientBrush></Border.Background></Border>
              <Border x:Name="glow" CornerRadius="6" Background="White" Opacity="0"
                      IsHitTestVisible="False"/>
            </Grid>

            <ControlTemplate.Triggers>
              <EventTrigger RoutedEvent="MouseEnter">
                <BeginStoryboard>
                  <Storyboard>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX"
                                     To="1.05" Duration="0:0:0.13"/>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY"
                                     To="1.05" Duration="0:0:0.13"/>
                    <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity"
                                     To="0.16" Duration="0:0:0.13"/>
                    <DoubleAnimation Storyboard.TargetName="shade" Storyboard.TargetProperty="Opacity"
                                     To="0.18" Duration="0:0:0.13"/>
                  </Storyboard>
                </BeginStoryboard>
              </EventTrigger>

              <EventTrigger RoutedEvent="MouseLeave">
                <BeginStoryboard>
                  <Storyboard>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX"
                                     To="1" Duration="0:0:0.18"/>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY"
                                     To="1" Duration="0:0:0.18"/>
                    <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity"
                                     To="0" Duration="0:0:0.18"/>
                    <DoubleAnimation Storyboard.TargetName="shade" Storyboard.TargetProperty="Opacity"
                                     To="0" Duration="0:0:0.18"/>
                  </Storyboard>
                </BeginStoryboard>
              </EventTrigger>

              <EventTrigger RoutedEvent="PreviewMouseLeftButtonDown">
                <BeginStoryboard>
                  <Storyboard>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX"
                                     To="0.95" Duration="0:0:0.06"/>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY"
                                     To="0.95" Duration="0:0:0.06"/>
                    <DoubleAnimation Storyboard.TargetName="shade" Storyboard.TargetProperty="Opacity"
                                     To="0" Duration="0:0:0.06"/>
                  </Storyboard>
                </BeginStoryboard>
              </EventTrigger>

              <EventTrigger RoutedEvent="PreviewMouseLeftButtonUp">
                <BeginStoryboard>
                  <Storyboard>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX"
                                     To="1.05" Duration="0:0:0.22">
                      <DoubleAnimation.EasingFunction>
                        <BackEase EasingMode="EaseOut" Amplitude="0.6"/>
                      </DoubleAnimation.EasingFunction>
                    </DoubleAnimation>
                    <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY"
                                     To="1.05" Duration="0:0:0.22">
                      <DoubleAnimation.EasingFunction>
                        <BackEase EasingMode="EaseOut" Amplitude="0.6"/>
                      </DoubleAnimation.EasingFunction>
                    </DoubleAnimation>
                  </Storyboard>
                </BeginStoryboard>
              </EventTrigger>

              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Background" Value="#3A3A40"/>
                <Setter Property="Foreground" Value="#E4D9B8"/>
                <Setter Property="Cursor" Value="Arrow"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
    <Style x:Key="GhostBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#262A34"/>
      <Setter Property="BorderBrush"><Setter.Value><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#FFF6C9" Offset="0"/><GradientStop Color="#F2C24A" Offset="0.18"/><GradientStop Color="#E3A836" Offset="0.36"/><GradientStop Color="#FFE9A0" Offset="0.52"/><GradientStop Color="#C98A1B" Offset="0.7"/><GradientStop Color="#FFDF85" Offset="1"/></LinearGradientBrush></Setter.Value></Setter>
      <Setter Property="BorderThickness" Value="1.5"/>
      <Setter Property="Foreground" Value="#FFE9A8"/>
    </Style>
    <!-- file-type chips: pick what you are hunting for -->
    <Style x:Key="Chip" TargetType="ToggleButton"><Setter Property="Effect" Value="{DynamicResource DR3DButton}"/><Setter Property="Foreground" Value="#FFE9A8"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Margin" Value="0,0,8,0"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="ToggleButton">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="csc" ScaleX="1" ScaleY="1"/></Grid.RenderTransform>
              <Border CornerRadius="16" Margin="0,8,0,-8" IsHitTestVisible="False" Visibility="{DynamicResource DR3DParts}"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="1,0"><GradientStop Color="#E0AA32" Offset="0"/><GradientStop Color="#FFE07A" Offset="0.16"/><GradientStop Color="#E3A836" Offset="0.34"/><GradientStop Color="#FFF0B0" Offset="0.5"/><GradientStop Color="#E3A836" Offset="0.66"/><GradientStop Color="#FFE07A" Offset="0.84"/><GradientStop Color="#E0AA32" Offset="1"/></LinearGradientBrush></Border.Background></Border>
              <Border x:Name="cb" CornerRadius="16" Background="#1C1F27" BorderBrush="#D9A93A"
                      BorderThickness="1.5" Padding="14,7">
                <ContentPresenter VerticalAlignment="Center"/>
              </Border>
              <Border CornerRadius="16" IsHitTestVisible="False" Visibility="{DynamicResource DR3DParts}" BorderThickness="0,0,0,4" BorderBrush="#55000000"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#40FFFFFF" Offset="0"/><GradientStop Color="#00FFFFFF" Offset="0.55"/></LinearGradientBrush></Border.Background></Border>
            </Grid>
            <ControlTemplate.Triggers>
              <Trigger Property="IsChecked" Value="True">
                <Setter TargetName="cb" Property="Background" Value="#F2C24A"/>
                <Setter TargetName="cb" Property="BorderBrush" Value="#FFF3BF"/>
                <Setter Property="Foreground" Value="#1A1204"/>
              </Trigger>
              <EventTrigger RoutedEvent="MouseEnter">
                <BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="csc" Storyboard.TargetProperty="ScaleX" To="1.07" Duration="0:0:0.13"/>
                  <DoubleAnimation Storyboard.TargetName="csc" Storyboard.TargetProperty="ScaleY" To="1.07" Duration="0:0:0.13"/>
                </Storyboard></BeginStoryboard>
              </EventTrigger>
              <EventTrigger RoutedEvent="MouseLeave">
                <BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="csc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.18"/>
                  <DoubleAnimation Storyboard.TargetName="csc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.18"/>
                </Storyboard></BeginStoryboard>
              </EventTrigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="TinyBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#262A34"/><Setter Property="BorderBrush" Value="#D9A93A"/><Setter Property="BorderThickness" Value="1.2"/>
      <Setter Property="Foreground" Value="#FFE9A8"/>
      <Setter Property="Padding" Value="10,4"/>
      <Setter Property="FontSize" Value="12"/>
    </Style>
    <Style x:Key="DangerBtn" TargetType="Button" BasedOn="{StaticResource Btn}">
      <Setter Property="Background" Value="#C63C3C"/>
      <Setter Property="Foreground" Value="White"/>
      <Setter Property="Padding" Value="22,11"/>
      <Setter Property="FontSize" Value="15"/>
      <Style.Triggers>
        <!-- Breathes gently once it is armed, so you can see it is ready. -->
        <Trigger Property="IsEnabled" Value="True">
          <Trigger.EnterActions>
            <BeginStoryboard x:Name="pulse">
              <Storyboard>
                <DoubleAnimation Storyboard.TargetProperty="Opacity" From="1" To="0.82"
                                 Duration="0:0:0.9" AutoReverse="True" RepeatBehavior="Forever"/>
              </Storyboard>
            </BeginStoryboard>
          </Trigger.EnterActions>
          <Trigger.ExitActions>
            <StopStoryboard BeginStoryboardName="pulse"/>
          </Trigger.ExitActions>
        </Trigger>
      </Style.Triggers>
    </Style>
  </Window.Resources>

  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <!-- header -->
    <Border Grid.Row="0" ClipToBounds="True" BorderThickness="0,0,0,3">
      <Border.BorderBrush><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#FFF6C9" Offset="0"/><GradientStop Color="#F2C24A" Offset="0.18"/><GradientStop Color="#E3A836" Offset="0.36"/><GradientStop Color="#FFE9A0" Offset="0.52"/><GradientStop Color="#C98A1B" Offset="0.7"/><GradientStop Color="#FFDF85" Offset="1"/></LinearGradientBrush></Border.BorderBrush>
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
          <GradientStop Color="#3A3E4B" Offset="0"/>
          <GradientStop Color="#15171D" Offset="0.5"/>
          <GradientStop Color="#050608" Offset="1"/>
        </LinearGradientBrush>
      </Border.Background>

      <Grid>
        <!-- slow light sweep across the banner -->
        <Rectangle Width="260" HorizontalAlignment="Left" IsHitTestVisible="False" Opacity="0.13">
          <Rectangle.Fill>
            <LinearGradientBrush StartPoint="0,0" EndPoint="1,0">
              <GradientStop Color="#00FFFFFF" Offset="0"/>
              <GradientStop Color="#FFFFFFFF" Offset="0.5"/>
              <GradientStop Color="#00FFFFFF" Offset="1"/>
            </LinearGradientBrush>
          </Rectangle.Fill>
          <Rectangle.RenderTransform>
            <TransformGroup>
              <SkewTransform AngleX="-22"/>
              <TranslateTransform x:Name="Sheen" X="-400"/>
            </TransformGroup>
          </Rectangle.RenderTransform>
          <Rectangle.Triggers>
            <EventTrigger RoutedEvent="Loaded">
              <BeginStoryboard>
                <Storyboard>
                  <DoubleAnimation Storyboard.TargetName="Sheen" Storyboard.TargetProperty="X"
                                   From="-400" To="2800" Duration="0:0:5.5"
                                   RepeatBehavior="Forever"/>
                </Storyboard>
              </BeginStoryboard>
            </EventTrigger>
          </Rectangle.Triggers>
        </Rectangle>

        <Grid Margin="26,10,26,10">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>

          <!-- two stacked sheets with a magnifier over them -->
          <Grid Grid.Column="0" Width="74" Height="74" Margin="0,0,16,0" VerticalAlignment="Center">
            <Grid.LayoutTransform><ScaleTransform ScaleX="0.75" ScaleY="0.75"/></Grid.LayoutTransform>
            <Border Width="40" Height="50" CornerRadius="5" Background="#F2C24A"
                    HorizontalAlignment="Left" VerticalAlignment="Top" Margin="4,2,0,0" Opacity="0.75"/>
            <Border Width="40" Height="50" CornerRadius="5" Background="White"
                    HorizontalAlignment="Left" VerticalAlignment="Top" Margin="13,10,0,0">
              <StackPanel Margin="7,9,7,0">
                <Rectangle Height="3" Fill="#C98A1B" RadiusX="1.5" RadiusY="1.5" Margin="0,0,0,4"/>
                <Rectangle Height="3" Fill="#E9CF8A" RadiusX="1.5" RadiusY="1.5" Margin="0,0,6,4"/>
                <Rectangle Height="3" Fill="#E9CF8A" RadiusX="1.5" RadiusY="1.5" Margin="0,0,2,0"/>
              </StackPanel>
            </Border>
            <Canvas HorizontalAlignment="Right" VerticalAlignment="Bottom" Width="40" Height="40">
              <Ellipse Canvas.Left="2" Canvas.Top="2" Width="26" Height="26"
                       Stroke="#FFD98A" StrokeThickness="4.5"/>
              <Rectangle Canvas.Left="24" Canvas.Top="24" Width="14" Height="5"
                         Fill="#FFD98A" RadiusX="2.5" RadiusY="2.5">
                <Rectangle.RenderTransform>
                  <RotateTransform Angle="45"/>
                </Rectangle.RenderTransform>
              </Rectangle>
            </Canvas>
          </Grid>

          <StackPanel Grid.Column="1" VerticalAlignment="Center">
            <TextBlock Foreground="White" FontSize="28" FontWeight="Bold"><Run Text="DRDirect" Foreground="#FFF6DC"/><Run Text=" Duplicate Finder" Foreground="#FFD970"/></TextBlock>
            <Border x:Name="TrialBadge" Background="#FFD166" CornerRadius="4" Padding="10,3"
                    HorizontalAlignment="Left" Margin="0,6,0,0" Visibility="Collapsed">
              <TextBlock x:Name="TrialBadgeText" Text="FREE TRY" Foreground="#7A4A00" FontSize="13" FontWeight="Bold"/>
            </Border>
            <!-- Wraps onto a second line when the window is narrow, so no word is ever cut off. -->
            <WrapPanel x:Name="HeaderLine" Orientation="Horizontal" Margin="0,2,0,0">
              <TextBlock Text="Only files that are 100% identical." Foreground="#FFF1CC" FontSize="16" TextWrapping="Wrap" VerticalAlignment="Center" Margin="0,0,12,0"/>
              <TextBlock x:Name="HeaderKept" Text="One copy is always kept." Foreground="#FFD970" FontSize="20" FontWeight="Bold" TextWrapping="Wrap" VerticalAlignment="Center" Margin="0,0,18,0"/>
              <StackPanel x:Name="HeaderVersion" Orientation="Horizontal" VerticalAlignment="Center">
                <Image x:Name="DRLogo" Width="30" Height="30" RenderOptions.BitmapScalingMode="HighQuality"/>
                <TextBlock x:Name="VersionText" Foreground="#FFE14D" FontSize="14" FontWeight="SemiBold"
                           VerticalAlignment="Center" Margin="8,0,0,0"/>
              </StackPanel>
            </WrapPanel>
          </StackPanel>

          <!-- the three checks that earn the word 'identical' -->
          <StackPanel Grid.Column="2" Orientation="Horizontal" VerticalAlignment="Center">
            <Border Background="#1C1F27" BorderBrush="#D9A93A" BorderThickness="1"
                    CornerRadius="8" Padding="12,6" Margin="0,0,10,0">
              <StackPanel>
                <TextBlock Text="STEP 1" Foreground="#FFD970" FontSize="12" FontWeight="Bold"/>
                <TextBlock Text="Same size" Foreground="White" FontSize="15" FontWeight="SemiBold"/>
              </StackPanel>
            </Border>
            <Border Background="#1C1F27" BorderBrush="#D9A93A" BorderThickness="1"
                    CornerRadius="8" Padding="12,6" Margin="0,0,10,0">
              <StackPanel>
                <TextBlock Text="STEP 2" Foreground="#FFD970" FontSize="12" FontWeight="Bold"/>
                <TextBlock Text="Same SHA-256" Foreground="White" FontSize="15" FontWeight="SemiBold"/>
              </StackPanel>
            </Border>
            <Border Background="#FFD98A" CornerRadius="8" Padding="12,6">
              <StackPanel>
                <TextBlock Text="STEP 3" Foreground="#8A5A0B" FontSize="12" FontWeight="Bold"/>
                <TextBlock Text="Byte-for-byte" Foreground="#5C3B00" FontSize="15" FontWeight="Bold"/>
              </StackPanel>
            </Border>
          </StackPanel>
        </Grid>
      </Grid>
    </Border>

    <!-- controls -->
    <Border Grid.Row="1" Background="#15171D" BorderBrush="#D9A93A" BorderThickness="0,0,0,1" Padding="22,10">
      <StackPanel>
        <Grid>
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="*"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <TextBlock Grid.Column="0" Text="Folder" VerticalAlignment="Center"
                     FontWeight="SemiBold" Foreground="#FFE9A8" Margin="0,0,10,0"/>
          <TextBox x:Name="TxtFolder" Grid.Column="1" Padding="8,7" VerticalContentAlignment="Center"
                   BorderBrush="#D9A93A" Background="#1C1F27"/>
          <Button x:Name="BtnBrowse" Grid.Column="2" Content="Browse" Style="{StaticResource GhostBtn}" Margin="10,0,0,0"/>
          <Button x:Name="BtnScan"   Grid.Column="3" Content="Scan for duplicates" Style="{StaticResource Btn}" Margin="10,0,0,0"/>
          <Button x:Name="BtnCancel" Grid.Column="4" Content="Stop" Style="{StaticResource GhostBtn}" Margin="10,0,0,0" Visibility="Collapsed"/>
          <Button x:Name="BtnUpdate" Grid.Column="5" Content="Check for updates" Style="{StaticResource GhostBtn}" Margin="10,0,0,0"/>
          <Button x:Name="BtnActivate" Grid.Column="6" Content="Activate" Style="{StaticResource GhostBtn}" Margin="10,0,0,0"/>
        </Grid>
        <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
          <CheckBox x:Name="ChkSub" Content="Include subfolders" IsChecked="True" VerticalAlignment="Center" Foreground="#FFE9A8"/>
          <TextBlock Text="Ignore files smaller than" VerticalAlignment="Center" Margin="24,0,8,0" Foreground="#FFE9A8"/>
          <ComboBox x:Name="CmbMin" Width="215" VerticalContentAlignment="Center" SelectedIndex="0">
            <ComboBoxItem Content="100 KB (recommended)"/>
            <ComboBoxItem Content="Any size"/>
          </ComboBox>
          <TextBlock Text="Also scan drives" VerticalAlignment="Center" FontWeight="SemiBold"
                     Foreground="#FFE9A8" Margin="28,0,12,0"/>
          <WrapPanel x:Name="DrivePanel" VerticalAlignment="Center"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
          <TextBlock Text="Include cloud files from" VerticalAlignment="Center" FontWeight="SemiBold"
                     Foreground="#FFE9A8" Margin="0,0,12,0"/>
          <CheckBox x:Name="ChkCloudICloud"   Content="iCloud"    VerticalAlignment="Center" Margin="0,0,14,0" Foreground="#FFE9A8"/>
          <CheckBox x:Name="ChkCloudGoogle"   Content="Google Drive" VerticalAlignment="Center" Margin="0,0,14,0" Foreground="#FFE9A8"/>
          <CheckBox x:Name="ChkCloudOneDrive" Content="OneDrive"  VerticalAlignment="Center" Margin="0,0,14,0" Foreground="#FFE9A8"/>
          <CheckBox x:Name="ChkCloudDropbox"  Content="Dropbox"   VerticalAlignment="Center" Margin="0,0,14,0" Foreground="#FFE9A8"/>
          <CheckBox x:Name="ChkCloudMega"     Content="MEGA"      VerticalAlignment="Center" Margin="0,0,14,0" Foreground="#FFE9A8"/>
          <TextBlock x:Name="LblCloudHint" VerticalAlignment="Center" Foreground="#FFD98A" FontSize="14" TextWrapping="Wrap" MaxWidth="420"/>
        </StackPanel>
        <StackPanel Orientation="Horizontal" Margin="0,8,0,0">
          <TextBlock Text="Look for" VerticalAlignment="Center" FontWeight="SemiBold"
                     Foreground="#FFE9A8" Margin="0,0,12,0"/>
          <ToggleButton x:Name="ChipAll" Style="{StaticResource Chip}" Content="Everything"/>
          <ToggleButton x:Name="ChipPic" Style="{StaticResource Chip}" Content="Pictures"/>
          <ToggleButton x:Name="ChipVid" Style="{StaticResource Chip}" Content="Videos"/>
          <ToggleButton x:Name="ChipAud" Style="{StaticResource Chip}" Content="Music &amp; audio"/>
          <ToggleButton x:Name="ChipDoc" Style="{StaticResource Chip}" Content="Documents"/>
          <ToggleButton x:Name="ChipArc" Style="{StaticResource Chip}" Content="Archives"/>
          <TextBlock x:Name="LblChips" VerticalAlignment="Center" Margin="8,0,0,0"
                     Foreground="#D8CBA0" FontSize="14"/>
        </StackPanel>

        <Border x:Name="CloudNote" Background="#1C1C20" BorderBrush="#D9A93A" BorderThickness="1"
                CornerRadius="6" Padding="12,8" Margin="0,10,0,0" Visibility="Collapsed">
          <TextBlock x:Name="CloudNoteText" Foreground="#FFD98A" TextWrapping="Wrap" FontSize="13"/>
        </Border>
      </StackPanel>
    </Border>

    <!-- results -->
    <Grid Grid.Row="2">
      <ScrollViewer x:Name="Scroller" VerticalScrollBarVisibility="Auto" Padding="18,10">
        <StackPanel>

          <!-- Result of a clean-up: how much room you got back. -->
          <Border x:Name="SavedPanel" Visibility="Collapsed" Opacity="0" Background="#12301F"
                  BorderBrush="#16835B" BorderThickness="2" CornerRadius="10"
                  Padding="24,20" Margin="0,0,0,18">
            <Border.RenderTransform>
              <TranslateTransform x:Name="SavedShift" Y="-14"/>
            </Border.RenderTransform>
            <Grid>
              <Grid.ColumnDefinitions>
                <ColumnDefinition Width="Auto"/>
                <ColumnDefinition Width="*"/>
                <ColumnDefinition Width="Auto"/>
              </Grid.ColumnDefinitions>

              <Border Grid.Column="0" Width="54" Height="54" CornerRadius="27" Background="#16835B"
                      Margin="0,0,18,0" RenderTransformOrigin="0.5,0.5">
                <Border.RenderTransform>
                  <ScaleTransform x:Name="TickPop" ScaleX="0.4" ScaleY="0.4"/>
                </Border.RenderTransform>
                <TextBlock Text="&#10003;" Foreground="White" FontSize="30" FontWeight="Bold"
                           HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>

              <StackPanel Grid.Column="1" VerticalAlignment="Center">
                <TextBlock x:Name="SavedBig" Text="You saved 0 bytes" FontSize="26" FontWeight="Bold"
                           Foreground="#5DF29A"/>
                <TextBlock x:Name="SavedSub" FontSize="13" Foreground="#5DF29A" Margin="0,3,0,0"
                           Text="Duplicates moved to the Recycle Bin."/>
              </StackPanel>

              <Border Grid.Column="2" Background="#16835B" CornerRadius="6" Padding="14,10"
                      VerticalAlignment="Center">
                <StackPanel>
                  <TextBlock Text="TOTAL THIS SESSION" Foreground="#C7EBDC" FontSize="12" FontWeight="Bold"/>
                  <TextBlock x:Name="SavedSession" Text="0 bytes" Foreground="White"
                             FontSize="17" FontWeight="Bold" HorizontalAlignment="Right"/>
                </StackPanel>
              </Border>
            </Grid>
          </Border>

          <!-- A quiet 'done' beat when a scan finishes: the tick draws itself in. -->
          <Border x:Name="ScanDone" Visibility="Collapsed" Opacity="0" Margin="0,0,0,8"
                  Padding="14,6" Background="#12301F" BorderBrush="#2F9E6B" BorderThickness="1" CornerRadius="12"
                  RenderTransformOrigin="0.5,0.5">
            <Border.RenderTransform><ScaleTransform x:Name="ScanDoneScale" ScaleX="1" ScaleY="1"/></Border.RenderTransform>
            <StackPanel Orientation="Horizontal" VerticalAlignment="Center">
              <Grid Width="34" Height="34" Margin="0,0,13,0">
                <Grid.LayoutTransform><ScaleTransform ScaleX="0.8" ScaleY="0.8"/></Grid.LayoutTransform>
                <Ellipse Stroke="#5DF29A" StrokeThickness="2.5"/>
                <Path x:Name="ScanDoneTick" Stroke="#5DF29A" StrokeThickness="3"
                      StrokeStartLineCap="Round" StrokeEndLineCap="Round" StrokeLineJoin="Round"
                      StrokeDashArray="9 100" StrokeDashOffset="9" Data="M9,17.5 L14,22.5 L25,11"/>
              </Grid>
              <StackPanel VerticalAlignment="Center">
                <TextBlock Text="Scan complete" Foreground="#5DF29A" FontSize="14" FontWeight="SemiBold"/>
                <TextBlock x:Name="ScanDoneSub" Foreground="#D8CBA0" FontSize="14"/>
              </StackPanel>
            </StackPanel>
          </Border>

          <UniformGrid x:Name="StatStrip" Columns="3" Margin="0,0,0,8" Visibility="Collapsed">
            <Border Background="#1C1F27" CornerRadius="12" BorderBrush="#FFE9A0" BorderThickness="5,1,1,1" Padding="16,8" Margin="0,0,12,0">
              <StackPanel>
                <TextBlock Text="DUPLICATE SETS" Foreground="#FFE9A0" FontSize="13" FontWeight="Bold"/>
                <TextBlock x:Name="StatSets" Foreground="#FFF6DC" Text="0" FontSize="22" FontWeight="SemiBold" Margin="0,2,0,0"/>
                <TextBlock Text="Groups of identical files" Foreground="#D8CBA0" FontSize="14"/>
              </StackPanel>
            </Border>
            <Border Background="#1C1F27" CornerRadius="12" BorderBrush="#F2C24A" BorderThickness="5,1,1,1" Padding="16,8" Margin="0,0,12,0">
              <StackPanel>
                <TextBlock Text="FILES TICKED" Foreground="#F2C24A" FontSize="13" FontWeight="Bold"/>
                <TextBlock x:Name="StatFiles" Foreground="#FFF6DC" Text="0" FontSize="22" FontWeight="SemiBold" Margin="0,2,0,0"/>
                <TextBlock Text="Copies marked to remove" Foreground="#D8CBA0" FontSize="14"/>
              </StackPanel>
            </Border>
            <Border Background="#1C1F27" CornerRadius="12" BorderBrush="#FFB547" BorderThickness="5,1,1,1" Padding="16,8">
              <StackPanel>
                <TextBlock Text="SPACE TO FREE" Foreground="#FFB547" FontSize="13" FontWeight="Bold"/>
                <TextBlock x:Name="StatSpace" Foreground="#FFF6DC" Text="0 bytes" FontSize="22" FontWeight="SemiBold" Margin="0,2,0,0"/>
                <TextBlock Text="Recovered once removed" Foreground="#D8CBA0" FontSize="14"/>
              </StackPanel>
            </Border>
          </UniformGrid>

          <Border x:Name="EmptyState" Background="#15171D" CornerRadius="16" BorderBrush="#F2C24A"
                  BorderThickness="2" Padding="48" Margin="0,8,0,0">
            <StackPanel HorizontalAlignment="Center" VerticalAlignment="Center">
              <Border x:Name="EmptyIcon" Width="82" Height="82" CornerRadius="41" HorizontalAlignment="Center" Margin="0,0,0,22">
                <Border.Background>
                  <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
                    <GradientStop Color="#FFE9A0" Offset="0"/>
                    <GradientStop Color="#E3A836" Offset="1"/>
                  </LinearGradientBrush>
                </Border.Background>
                <TextBlock Text="&#9906;" Foreground="#1A1204" FontSize="40" FontWeight="Bold"
                           HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
              <TextBlock x:Name="EmptyTitle" Text="No scan yet" FontSize="26" FontWeight="SemiBold"
                         Foreground="#FFF6DC" HorizontalAlignment="Center"/>
              <TextBlock x:Name="EmptyHint" Margin="0,10,0,0" Foreground="#D8CBA0" TextAlignment="Center"
                         MaxWidth="460" TextWrapping="Wrap"
                         Text="Pick a folder and press Scan. Every match is proved byte-for-byte before it is shown."/>
              <Border Background="#12301F" BorderBrush="#2F9E6B" BorderThickness="1" CornerRadius="20"
                      Padding="16,8" Margin="0,22,0,0" HorizontalAlignment="Center" x:Name="EmptyPromise">
                <TextBlock Text="Nothing is ever deleted without your say-so" Foreground="#5DF29A"
                           FontSize="14" FontWeight="SemiBold"/>
              </Border>
            </StackPanel>
          </Border>

          <!-- While a scan runs: a magnifier sweeping a circle, so it is obvious
               the program is looking rather than stuck. -->
          <Border x:Name="ScanBusy" Background="#15171D" CornerRadius="10" BorderBrush="#D9A93A"
                  BorderThickness="1" Padding="40" Margin="0,40,0,0" Visibility="Collapsed">
            <StackPanel HorizontalAlignment="Center">
              <Grid Width="120" Height="120" HorizontalAlignment="Center">
                <Ellipse Width="104" Height="104" Stroke="#D9A93A" StrokeThickness="10"/>
                <Grid x:Name="SweepHost" Width="120" Height="120" RenderTransformOrigin="0.5,0.5">
                  <Grid.RenderTransform>
                    <RotateTransform x:Name="SweepSpin" Angle="0"/>
                  </Grid.RenderTransform>
                  <TextBlock Text="&#128269;" Foreground="#FFD970" FontSize="38" HorizontalAlignment="Center"
                             VerticalAlignment="Top" Margin="0,-4,0,0"/>
                </Grid>
              </Grid>
              <TextBlock x:Name="ScanBusyTitle" Text="Searching..." FontSize="20" FontWeight="SemiBold"
                         Foreground="#FFD970" HorizontalAlignment="Center" Margin="0,14,0,0"/>
              <TextBlock x:Name="ScanBusyHint" Margin="0,8,0,0" Foreground="#D8CBA0" TextAlignment="Center"
                         Text="Looking through your files."/>
            </StackPanel>
          </Border>

          <ItemsControl x:Name="GroupList">
            <ItemsControl.ItemTemplate>
              <DataTemplate>
                <Border Background="#15171D" CornerRadius="10" BorderBrush="#D9A93A" BorderThickness="2"
                        Margin="0,0,0,10">
                  <StackPanel>
                    <Border Background="#3A1B1E" CornerRadius="8,8,0,0" Padding="14,6">
                      <Grid>
                        <Grid.ColumnDefinitions>
                          <ColumnDefinition Width="Auto"/>
                          <ColumnDefinition Width="*"/>
                          <ColumnDefinition Width="Auto"/>
                        </Grid.ColumnDefinitions>

                        <!-- what the file actually is -->
                        <Border Grid.Column="0" Width="54" Height="54" CornerRadius="6" Background="White"
                                BorderBrush="#F0B4B4" BorderThickness="1" Margin="0,0,14,0">
                          <Grid>
                            <Image Source="{Binding Preview}" Stretch="Uniform" Margin="3"
                                   RenderOptions.BitmapScalingMode="HighQuality"/>
                            <TextBlock x:Name="glyph" Text="{Binding NoPreviewGlyph}" FontSize="13" FontWeight="Bold"
                                       Foreground="#8A94A6" HorizontalAlignment="Center" VerticalAlignment="Center"
                                       Visibility="Collapsed"/>
                          </Grid>
                        </Border>

                        <StackPanel Grid.Column="1" VerticalAlignment="Center">
                          <TextBlock Text="{Binding HeaderText}" FontSize="17" FontWeight="Bold" Foreground="#FFC2C2"/>
                          <TextBlock Text="{Binding KindText}" FontSize="13" Foreground="#FFD98A" Margin="0,2,0,0"/>
                          <TextBlock Text="{Binding HashText}" FontSize="13" Foreground="#E0B878"
                                     FontFamily="Consolas" Margin="0,4,0,0"/>
                        </StackPanel>
                        <Border Grid.Column="2" Background="#C63C3C" CornerRadius="5" Padding="12,6" VerticalAlignment="Center">
                          <TextBlock Text="{Binding WasteText}" Foreground="White" FontWeight="Bold"/>
                        </Border>
                      </Grid>
                    </Border>

                    <ItemsControl ItemsSource="{Binding Files}" Margin="0,3,0,4">
                      <ItemsControl.ItemTemplate>
                        <DataTemplate>
                          <Border x:Name="row" Padding="12,5" Margin="8,2" CornerRadius="6" Background="#2B1A1D">
                            <Grid>
                              <Grid.ColumnDefinitions>
                                <ColumnDefinition Width="Auto"/>
                                <ColumnDefinition Width="150"/>
                                <ColumnDefinition Width="*"/>
                                <ColumnDefinition Width="Auto"/>
                              </Grid.ColumnDefinitions>

                              <CheckBox x:Name="cb" Grid.Column="0" VerticalAlignment="Center" Margin="0,0,12,0"
                                        IsChecked="{Binding IsSelected}"/>

                              <Grid Grid.Column="1" HorizontalAlignment="Left" VerticalAlignment="Center">
                                <!-- halo only exists on rows that are actually being removed -->
                                <Border x:Name="halo" CornerRadius="6" Background="#C63C3C" Opacity="0"
                                        Margin="-4" IsHitTestVisible="False"
                                        RenderTransformOrigin="0.5,0.5">
                                  <Border.RenderTransform>
                                    <ScaleTransform x:Name="haloScale" ScaleX="1" ScaleY="1"/>
                                  </Border.RenderTransform>
                                </Border>
                                <Border x:Name="badge" Background="#C63C3C" CornerRadius="4"
                                        Padding="8,4" RenderTransformOrigin="0.5,0.5">
                                  <Border.RenderTransform>
                                    <ScaleTransform x:Name="badgeScale" ScaleX="1" ScaleY="1"/>
                                  </Border.RenderTransform>
                                  <TextBlock Text="{Binding RoleText}" Foreground="White"
                                             FontSize="13" FontWeight="Bold"/>
                                </Border>
                              </Grid>

                              <StackPanel Grid.Column="2" Margin="14,0,0,0">
                                <TextBlock Text="{Binding FileName}" FontWeight="SemiBold" Foreground="#FFF6DC"
                                           TextTrimming="CharacterEllipsis"/>
                                <TextBlock Text="{Binding Folder}" FontSize="14" Foreground="#D8CBA0"
                                           TextTrimming="CharacterEllipsis"/>
                              </StackPanel>

                              <StackPanel Grid.Column="3" Orientation="Horizontal" HorizontalAlignment="Right" VerticalAlignment="Center">
                                <StackPanel Margin="0,0,14,0" VerticalAlignment="Center" MinWidth="120">
                                  <TextBlock Text="{Binding SizeText}" HorizontalAlignment="Right"
                                             Foreground="#FFE9A8" FontWeight="SemiBold"/>
                                  <TextBlock Text="{Binding Modified}" HorizontalAlignment="Right"
                                             FontSize="14" Foreground="#D8CBA0"/>
                                  <TextBlock Text="{Binding RowNote}" HorizontalAlignment="Right"
                                             FontSize="14" Foreground="#5DF29A" FontWeight="SemiBold">
                                    <TextBlock.Style>
                                      <Style TargetType="TextBlock">
                                        <Style.Triggers>
                                          <Trigger Property="Text" Value=""><Setter Property="Visibility" Value="Collapsed"/></Trigger>
                                          <Trigger Property="Text" Value="{x:Null}"><Setter Property="Visibility" Value="Collapsed"/></Trigger>
                                        </Style.Triggers>
                                      </Style>
                                    </TextBlock.Style>
                                  </TextBlock>
                                </StackPanel>
                                <Button x:Name="btnView" Tag="view" Content="Open file"
                                        Style="{StaticResource TinyBtn}" Margin="0,0,6,0" VerticalAlignment="Center"
                                        ToolTip="Open this file so you can see exactly what it is"/>
                                <Button x:Name="btnFolder" Tag="folder" Content="Show in folder"
                                        Style="{StaticResource TinyBtn}" VerticalAlignment="Center"
                                        ToolTip="Open the containing folder with this file highlighted"/>
                              </StackPanel>
                            </Grid>
                          </Border>
                          <DataTemplate.Triggers>

                            <!-- Ticked duplicate: red, pulsing, with a spreading halo.
                                 This is the only state that moves. -->
                            <MultiDataTrigger>
                              <MultiDataTrigger.Conditions>
                                <Condition Binding="{Binding IsKeeper}"   Value="False"/>
                                <Condition Binding="{Binding IsSelected}" Value="True"/>
                                <Condition Binding="{Binding IsRemoved}"  Value="False"/>
                              </MultiDataTrigger.Conditions>
                              <MultiDataTrigger.EnterActions>
                                <BeginStoryboard x:Name="dangerPulse">
                                  <Storyboard>
                                    <DoubleAnimation Storyboard.TargetName="badgeScale" Storyboard.TargetProperty="ScaleX"
                                                     From="1" To="1.09" Duration="0:0:0.75"
                                                     AutoReverse="True" RepeatBehavior="Forever"/>
                                    <DoubleAnimation Storyboard.TargetName="badgeScale" Storyboard.TargetProperty="ScaleY"
                                                     From="1" To="1.09" Duration="0:0:0.75"
                                                     AutoReverse="True" RepeatBehavior="Forever"/>
                                    <DoubleAnimation Storyboard.TargetName="badge" Storyboard.TargetProperty="Opacity"
                                                     From="1" To="0.72" Duration="0:0:0.75"
                                                     AutoReverse="True" RepeatBehavior="Forever"/>
                                    <DoubleAnimation Storyboard.TargetName="haloScale" Storyboard.TargetProperty="ScaleX"
                                                     From="1" To="1.3" Duration="0:0:1.5" RepeatBehavior="Forever"/>
                                    <DoubleAnimation Storyboard.TargetName="haloScale" Storyboard.TargetProperty="ScaleY"
                                                     From="1" To="1.5" Duration="0:0:1.5" RepeatBehavior="Forever"/>
                                    <DoubleAnimation Storyboard.TargetName="halo" Storyboard.TargetProperty="Opacity"
                                                     From="0.35" To="0" Duration="0:0:1.5" RepeatBehavior="Forever"/>
                                  </Storyboard>
                                </BeginStoryboard>
                              </MultiDataTrigger.EnterActions>
                              <MultiDataTrigger.ExitActions>
                                <!-- Untick it and it stops dead, then settles green. -->
                                <StopStoryboard BeginStoryboardName="dangerPulse"/>
                                <BeginStoryboard>
                                  <Storyboard>
                                    <DoubleAnimation Storyboard.TargetName="badgeScale" Storyboard.TargetProperty="ScaleX"
                                                     To="1" Duration="0:0:0.2"/>
                                    <DoubleAnimation Storyboard.TargetName="badgeScale" Storyboard.TargetProperty="ScaleY"
                                                     To="1" Duration="0:0:0.2"/>
                                    <DoubleAnimation Storyboard.TargetName="badge" Storyboard.TargetProperty="Opacity"
                                                     To="1" Duration="0:0:0.2"/>
                                    <DoubleAnimation Storyboard.TargetName="halo" Storyboard.TargetProperty="Opacity"
                                                     To="0" Duration="0:0:0.2"/>
                                  </Storyboard>
                                </BeginStoryboard>
                              </MultiDataTrigger.ExitActions>
                            </MultiDataTrigger>

                            <!-- Unticked duplicate: safe now, so green and still. -->
                            <MultiDataTrigger>
                              <MultiDataTrigger.Conditions>
                                <Condition Binding="{Binding IsKeeper}"   Value="False"/>
                                <Condition Binding="{Binding IsSelected}" Value="False"/>
                                <Condition Binding="{Binding IsRemoved}"  Value="False"/>
                              </MultiDataTrigger.Conditions>
                              <Setter TargetName="row"   Property="Background" Value="#12301F"/>
                              <Setter TargetName="badge" Property="Background" Value="#16835B"/>
                            </MultiDataTrigger>

                            <DataTrigger Binding="{Binding IsKeeper}" Value="True">
                              <Setter TargetName="row"   Property="Background" Value="#12301F"/>
                              <Setter TargetName="badge" Property="Background" Value="#16835B"/>
                              <Setter TargetName="cb"    Property="Visibility" Value="Hidden"/>
                            </DataTrigger>

                            <DataTrigger Binding="{Binding IsRemoved}" Value="True">
                              <Setter TargetName="row"   Property="Background" Value="#2A2D36"/>
                              <Setter TargetName="row"   Property="Opacity"    Value="0.55"/>
                              <Setter TargetName="badge" Property="Background" Value="#98A2B3"/>
                              <Setter TargetName="cb"    Property="Visibility" Value="Hidden"/>
                            </DataTrigger>
                          </DataTemplate.Triggers>
                        </DataTemplate>
                      </ItemsControl.ItemTemplate>
                    </ItemsControl>
                  </StackPanel>
                </Border>
                <DataTemplate.Triggers>
                  <DataTrigger Binding="{Binding HasPreview}" Value="False">
                    <Setter TargetName="glyph" Property="Visibility" Value="Visible"/>
                  </DataTrigger>
                </DataTemplate.Triggers>
              </DataTemplate>
            </ItemsControl.ItemTemplate>
          </ItemsControl>
        </StackPanel>
      </ScrollViewer>
    </Grid>

    <!-- footer -->
    <Border Grid.Row="3" Background="#15171D" BorderBrush="#D9A93A" BorderThickness="0,1,0,0" Padding="22,14">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Grid Grid.Column="0" VerticalAlignment="Center">
          <Grid.ColumnDefinitions>
            <ColumnDefinition Width="Auto" MinWidth="170"/>
            <ColumnDefinition Width="Auto"/>
          </Grid.ColumnDefinitions>
          <Grid.RowDefinitions>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
            <RowDefinition Height="Auto"/>
          </Grid.RowDefinitions>
          <TextBlock x:Name="LblSummary" Grid.Row="0" Grid.Column="0" Text="Ready." FontWeight="Bold" FontSize="17" TextWrapping="Wrap" MaxWidth="300"
                     Foreground="#FFF6DC" VerticalAlignment="Center" RenderTransformOrigin="0,0.5">
            <TextBlock.RenderTransform>
              <ScaleTransform x:Name="SummaryScale" ScaleX="1" ScaleY="1"/>
            </TextBlock.RenderTransform>
          </TextBlock>
          <Button x:Name="BtnBack" Grid.Row="0" Grid.Column="1" Style="{StaticResource Btn}" Margin="10,0,0,0" VerticalAlignment="Center" Padding="16,9" Foreground="#FFE9A8" BorderBrush="#F2C24A" BorderThickness="1.5" FontWeight="Bold" FontSize="15"><Button.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#4A4A52" Offset="0"/><GradientStop Color="#222227" Offset="0.55"/><GradientStop Color="#0C0C0F" Offset="1"/></LinearGradientBrush></Button.Background><StackPanel Orientation="Horizontal"><Viewbox Width="44" Height="44" VerticalAlignment="Center" Margin="0,-10,10,-10" IsHitTestVisible="False"><Canvas Width="64" Height="64"><Canvas.Resources><LinearGradientBrush x:Key="DbChrome" StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#FFFFFF" Offset="0"/><GradientStop Color="#A9B8CF" Offset="0.2"/><GradientStop Color="#4A5A73" Offset="0.45"/><GradientStop Color="#E8EEF8" Offset="0.65"/><GradientStop Color="#6B7A92" Offset="0.85"/><GradientStop Color="#C9D5E8" Offset="1"/></LinearGradientBrush><RadialGradientBrush x:Key="DbOrb" GradientOrigin="0.32,0.25" Center="0.4,0.4" RadiusX="0.75" RadiusY="0.75"><GradientStop Color="#E4F3FF" Offset="0"/><GradientStop Color="#6FAEFF" Offset="0.25"/><GradientStop Color="#1F5FE0" Offset="0.65"/><GradientStop Color="#061F66" Offset="1"/></RadialGradientBrush><LinearGradientBrush x:Key="DbGold" StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#FFF4B8" Offset="0"/><GradientStop Color="#F2B91C" Offset="0.45"/><GradientStop Color="#9A6000" Offset="1"/></LinearGradientBrush><LinearGradientBrush x:Key="DbGloss" StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#E6FFFFFF" Offset="0"/><GradientStop Color="#1AFFFFFF" Offset="0.6"/><GradientStop Color="#00FFFFFF" Offset="1"/></LinearGradientBrush></Canvas.Resources><Canvas.Effect><DropShadowEffect BlurRadius="7" ShadowDepth="4" Direction="270" Opacity="0.6"/></Canvas.Effect><Ellipse Canvas.Left="5" Canvas.Top="9" Width="54" Height="54" Fill="#2A3548"/><Ellipse Canvas.Left="5" Canvas.Top="5" Width="54" Height="54" Fill="{StaticResource DbChrome}"/><Ellipse Canvas.Left="10" Canvas.Top="10" Width="44" Height="44" Fill="{StaticResource DbOrb}" Stroke="#8FE6FF" StrokeThickness="1"/><Path Data="M32,15 L14,31 h5 v14 h10 v-9 h6 v9 h10 v-14 h5 z" Fill="#7A4A00"><Path.RenderTransform><TranslateTransform Y="3"/></Path.RenderTransform></Path><Path Data="M32,15 L14,31 h5 v14 h10 v-9 h6 v9 h10 v-14 h5 z" Fill="{StaticResource DbGold}" Stroke="#FFF6B8" StrokeThickness="1.2" StrokeLineJoin="Round"/><Path Data="M32,15 L14,31 h8 l10,-9 l10,9 h8 z" Fill="{StaticResource DbGloss}" Opacity="0.7"/><Ellipse Canvas.Left="11" Canvas.Top="11" Width="26" Height="12" Fill="{StaticResource DbGloss}"><Ellipse.RenderTransform><RotateTransform Angle="-25" CenterX="13" CenterY="6"/></Ellipse.RenderTransform></Ellipse></Canvas></Viewbox><TextBlock Text="Back to the Cleaner" VerticalAlignment="Center" Foreground="#FFE9A8"/></StackPanel></Button>
          <ProgressBar x:Name="Bar" Grid.Row="2" Grid.Column="0" Grid.ColumnSpan="2" Height="6" Margin="0,8,16,0"
                       Visibility="Collapsed" Foreground="#F6C955" Background="#262A34" BorderThickness="0"/>
        </Grid>
        <WrapPanel Grid.Column="1" HorizontalAlignment="Right" VerticalAlignment="Center" Margin="16,0,0,0">
        <Border x:Name="AckBox" Background="#1C1C20" BorderBrush="#D9A93A" BorderThickness="1"
                CornerRadius="6" Padding="12,8" Margin="0,3,12,3" VerticalAlignment="Center"
                Visibility="Collapsed">
          <CheckBox x:Name="ChkAck" VerticalContentAlignment="Center" Foreground="#FFD98A" FontWeight="SemiBold">
            <TextBlock TextWrapping="Wrap" MaxWidth="300"
                       Text="I have looked at these files and agree to remove the ticked duplicates"/>
          </CheckBox>
        </Border>
          <Button x:Name="BtnNone" Content="Untick all" Style="{StaticResource GhostBtn}"
                  Margin="0,3,10,3" IsEnabled="False"/>
          <Button x:Name="BtnDelete" Content="Move ticked duplicates to Recycle Bin"
                  Style="{StaticResource DangerBtn}" Margin="0,3,0,3" IsEnabled="False"/>
        </WrapPanel>
      </Grid>
    </Border>
  </Grid>
</Window>
'@

$reader = New-Object System.Xml.XmlNodeReader ([xml]$xaml)
# Same "3D look" switch as the Cleaner's Dashboard: off there means flat here.
function Set-DR3DFromCleaner {
    param($Window)
    try {
        $v = Get-ItemProperty -LiteralPath 'HKCU:\Software\DRDirect\PC Cleaner' -Name 'Buttons3D' -ErrorAction Stop
        if ([int]$v.Buttons3D -eq 0) { $Window.Resources['DR3DButton'] = $null; $Window.Resources['DR3DParts'] = [Windows.Visibility]::Collapsed }
    } catch { }
}
$win = [Windows.Markup.XamlReader]::Load($reader); if ('DRDirect.Gold' -as [type]) { try { [DRDirect.Gold]::Dress($win) } catch { } }
Set-DR3DFromCleaner $win
# Small screens (a 15 inch laptop): shrink everything to fit instead of opening
# a window bigger than the screen. Big screens are left exactly as they were.
try {
    $drArea = [Windows.SystemParameters]::WorkArea
    $drFit = [Math]::Max(0.6, [Math]::Min(1.0, [Math]::Min($drArea.Height / 640.0, $drArea.Width / 1000.0)))
    if ($drFit -lt 0.99) {
        $win.Content.LayoutTransform = New-Object Windows.Media.ScaleTransform($drFit, $drFit)
        $win.MinWidth = [Math]::Floor($win.MinWidth * $drFit)
        $win.MinHeight = [Math]::Floor($win.MinHeight * $drFit)
        $win.Width = [Math]::Min($win.Width, $drArea.Width * 0.92)
        $win.Height = [Math]::Min($win.Height, $drArea.Height * 0.92)
    }
} catch { }

# Ctrl + mouse wheel (or Ctrl + / Ctrl -) makes the whole window bigger or smaller, like the Cleaner;
# Ctrl 0 puts it back. The size is kept the moment it changes, so it is the same next time.
$script:DRZoom = 1.0
$script:DRZoomBase = 1.0
$script:DRZoomWin = $win
try {
    $t = $script:DRZoomWin.Content.LayoutTransform
    if ($t -is [Windows.Media.ScaleTransform]) { $script:DRZoomBase = [double]$t.ScaleX }
} catch { }
function Set-DRPageZoom {
    param([double]$Zoom, [switch]$NoSave)
    $script:DRZoom = [Math]::Round([Math]::Max(0.5, [Math]::Min(2.0, $Zoom)), 2)
    $s = $script:DRZoomBase * $script:DRZoom
    $script:DRZoomWin.Content.LayoutTransform = New-Object Windows.Media.ScaleTransform($s, $s)
    if (-not $NoSave -and -not ($TestMode -or $NoShow)) {
        try {
            $zk = 'HKCU:\Software\DRDirect\PC Cleaner'
            if (-not (Test-Path -LiteralPath $zk)) { New-Item -Path $zk -Force | Out-Null }
            Set-ItemProperty -LiteralPath $zk -Name 'FinderZoom' -Value ([string]$script:DRZoom.ToString([Globalization.CultureInfo]::InvariantCulture)) -Type String
        } catch { }
    }
}
if (-not ($TestMode -or $NoShow)) {
    try {
        $zSaved = (Get-ItemProperty -LiteralPath 'HKCU:\Software\DRDirect\PC Cleaner' -Name 'FinderZoom' -ErrorAction Stop).'FinderZoom'
        $zValue = 0.0
        if ([double]::TryParse([string]$zSaved, [Globalization.NumberStyles]::Float, [Globalization.CultureInfo]::InvariantCulture, [ref]$zValue) -and $zValue -ge 0.5 -and $zValue -le 2.0) {
            Set-DRPageZoom $zValue -NoSave
        }
    } catch { }
}
$script:DRZoomWin.Add_PreviewKeyDown({
    param($sender, $e)
    if (([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) -eq 0) { return }
    switch ([string]$e.Key) {
        { $_ -in 'OemPlus','Add' }       { Set-DRPageZoom ($script:DRZoom + 0.1); $e.Handled = $true }
        { $_ -in 'OemMinus','Subtract' } { Set-DRPageZoom ($script:DRZoom - 0.1); $e.Handled = $true }
        { $_ -in 'D0','NumPad0' }        { Set-DRPageZoom 1.0; $e.Handled = $true }
    }
})
$script:DRZoomWin.Add_PreviewMouseWheel({
    param($sender, $e)
    if (([Windows.Input.Keyboard]::Modifiers -band [Windows.Input.ModifierKeys]::Control) -eq 0) { return }
    Set-DRPageZoom ($script:DRZoom + $(if ($e.Delta -gt 0) { 0.1 } else { -0.1 }))
    $e.Handled = $true
})


# As the compiled exe the taskbar icon comes from the exe; as the updated script
# (hosted by powershell.exe) nothing sets one, so Windows shows the PowerShell
# icon. Give the window its own DRDirect icon and a stable app identity so both
# ways look the same.
try {
    $iconB64 = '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'
    try {
        $bmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $bmp.BeginInit()
        $bmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $bmp.StreamSource = New-Object System.IO.MemoryStream (,[Convert]::FromBase64String($iconB64))
        $bmp.EndInit()
        $bmp.Freeze()
        $win.Icon = $bmp
    } catch { }
    if (-not ([System.Management.Automation.PSTypeName]'DRDirect.AppIdFinder').Type) {
        Add-Type -Namespace DRDirect -Name AppIdFinder -MemberDefinition @'
[System.Runtime.InteropServices.DllImport("shell32.dll", CharSet=System.Runtime.InteropServices.CharSet.Unicode)]
public static extern int SetCurrentProcessExplicitAppUserModelID(string AppID);
'@ -ErrorAction Stop
    }
    [void][DRDirect.AppIdFinder]::SetCurrentProcessExplicitAppUserModelID('DRDirect.DuplicateFinder')
} catch { }

# Never open larger than the visible screen, or the title bar and its buttons
# land off the top of a small or scaled display. Clamp to the work area.
try {
    $wa = [System.Windows.SystemParameters]::WorkArea
    if ($win.MinHeight -gt $wa.Height) { $win.MinHeight = $wa.Height }
    if ($win.MinWidth  -gt $wa.Width)  { $win.MinWidth  = $wa.Width }
    if ($win.Height -gt $wa.Height) { $win.Height = $wa.Height }
    if ($win.Width  -gt $wa.Width)  { $win.Width  = $wa.Width }
    $win.MaxHeight = $wa.Height
    $win.MaxWidth  = $wa.Width
} catch { }

$ui = @{}
foreach ($n in 'TxtFolder', 'BtnBrowse', 'BtnScan', 'BtnCancel', 'BtnUpdate', 'BtnActivate', 'SummaryScale', 'ChkSub', 'CmbMin', 'GroupList',
    'VersionText', 'DRLogo', 'EmptyState', 'EmptyTitle', 'EmptyHint', 'StatStrip', 'StatSets', 'StatFiles', 'StatSpace', 'ScanDone', 'ScanDoneScale', 'ScanDoneTick', 'ScanDoneSub', 'ScanBusy', 'SweepSpin', 'ScanBusyHint', 'LblSummary', 'Bar', 'BtnBack', 'BtnNone', 'BtnDelete', 'Scroller',
    'TrialBadge', 'TrialBadgeText', 'AckBox', 'ChkAck', 'ChkCloudICloud', 'ChkCloudGoogle', 'ChkCloudOneDrive', 'ChkCloudDropbox', 'ChkCloudMega', 'LblCloudHint', 'DrivePanel', 'ChipAll', 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc',
    'ChipArc', 'LblChips', 'CloudNote', 'CloudNoteText', 'SavedPanel', 'SavedBig', 'SavedSub', 'SavedSession', 'SavedShift', 'TickPop') {
    $ui[$n] = $win.FindName($n)
}

$groups = New-Object System.Collections.ObjectModel.ObservableCollection[DRD.DupGroup]
$ui.GroupList.ItemsSource = $groups

if ($StartFolder) {
    $ui.TxtFolder.Text = $StartFolder
} else {
    $ui.TxtFolder.Text = [Environment]::GetFolderPath('UserProfile')
}

$state = [hashtable]::Synchronized(@{})
$script:runspace = $null
$script:handle = $null
$script:DRSearchingSign = $null
$script:ps = $null

$timer = New-Object System.Windows.Threading.DispatcherTimer
$timer.Interval = [TimeSpan]::FromMilliseconds(250)

function Set-Busy {
    param([bool]$Busy)

    # The sweeping magnifier only spins while a scan is actually running.
    try {
        if ($Busy) {
            $ui.EmptyState.Visibility = 'Collapsed'
            if ($ui.ScanDone) { $ui.ScanDone.Visibility = 'Collapsed' }
            $ui.ScanBusy.Visibility = 'Visible'
            $spin = New-Object Windows.Media.Animation.DoubleAnimation(0, 360,
                (New-Object Windows.Duration ([TimeSpan]::FromMilliseconds(1400))))
            $spin.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
            $ui.SweepSpin.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $spin)
        } else {
            $ui.SweepSpin.BeginAnimation([Windows.Media.RotateTransform]::AngleProperty, $null)
            $ui.ScanBusy.Visibility = 'Collapsed'
        }
    } catch { }

    $ui.BtnScan.IsEnabled = -not $Busy
    $ui.BtnBrowse.IsEnabled = -not $Busy
    $ui.BtnDelete.IsEnabled = (-not $Busy) -and ($groups.Count -gt 0)
    $ui.BtnNone.IsEnabled = (-not $Busy) -and ($groups.Count -gt 0)
    $ui.BtnCancel.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
    $ui.Bar.Visibility = if ($Busy) { 'Visible' } else { 'Collapsed' }
}

$ImageExt = @('.jpg', '.jpeg', '.png', '.gif', '.bmp', '.tif', '.tiff', '.ico', '.webp')

# What each chip covers. Tick several and they add together.
$TypeSets = @{
    Pic = @('.jpg', '.jpeg', '.png', '.gif', '.bmp', '.tif', '.tiff', '.webp', '.heic', '.heif',
        '.ico', '.svg', '.raw', '.cr2', '.cr3', '.nef', '.arw', '.orf', '.rw2', '.dng', '.psd')
    Vid = @('.mp4', '.m4v', '.mov', '.avi', '.mkv', '.wmv', '.webm', '.flv', '.mpg', '.mpeg',
        '.m2v', '.3gp', '.3g2', '.mts', '.m2ts', '.ts', '.vob', '.ogv', '.divx', '.rm',
        '.rmvb', '.asf', '.f4v', '.mxf')
    Aud = @('.mp3', '.m4a', '.aac', '.wav', '.flac', '.ogg', '.oga', '.opus', '.wma', '.aiff',
        '.aif', '.alac', '.ape', '.mid', '.midi', '.amr', '.m4b', '.wv')
    Doc = @('.pdf', '.doc', '.docx', '.xls', '.xlsx', '.ppt', '.pptx', '.txt', '.rtf', '.csv',
        '.odt', '.ods', '.odp', '.epub', '.mobi', '.pages', '.numbers')
    Arc = @('.zip', '.rar', '.7z', '.tar', '.gz', '.bz2', '.xz', '.iso', '.cab', '.tgz')
}

$KindMap = @{
    # pictures
    '.jpg' = 'JPEG photo'; '.jpeg' = 'JPEG photo'; '.png' = 'PNG image'; '.gif' = 'GIF image'
    '.bmp' = 'Bitmap image'; '.tif' = 'TIFF image'; '.tiff' = 'TIFF image'; '.webp' = 'WebP image'
    '.heic' = 'HEIC photo'; '.heif' = 'HEIF photo'; '.ico' = 'Icon'; '.svg' = 'SVG graphic'
    '.raw' = 'RAW photo'; '.cr2' = 'Canon RAW photo'; '.nef' = 'Nikon RAW photo'
    '.arw' = 'Sony RAW photo'; '.dng' = 'DNG RAW photo'; '.psd' = 'Photoshop file'

    # video
    '.mp4' = 'MP4 video'; '.m4v' = 'MP4 video'; '.mov' = 'QuickTime video'; '.avi' = 'AVI video'
    '.mkv' = 'MKV video'; '.wmv' = 'WMV video'; '.webm' = 'WebM video'; '.flv' = 'Flash video'
    '.mpg' = 'MPEG video'; '.mpeg' = 'MPEG video'; '.m2v' = 'MPEG video'; '.3gp' = 'Phone video'
    '.3g2' = 'Phone video'; '.mts' = 'Camcorder video'; '.m2ts' = 'Camcorder video'
    '.ts' = 'Video stream'; '.vob' = 'DVD video'; '.ogv' = 'OGG video'; '.divx' = 'DivX video'
    '.rm' = 'RealMedia video'; '.rmvb' = 'RealMedia video'; '.asf' = 'ASF video'
    '.f4v' = 'Flash video'; '.mxf' = 'Broadcast video'

    # audio
    '.mp3' = 'MP3 audio'; '.m4a' = 'AAC audio'; '.aac' = 'AAC audio'; '.wav' = 'WAV audio'
    '.flac' = 'FLAC audio'; '.ogg' = 'OGG audio'; '.oga' = 'OGG audio'; '.opus' = 'Opus audio'
    '.wma' = 'WMA audio'; '.aiff' = 'AIFF audio'; '.aif' = 'AIFF audio'; '.alac' = 'ALAC audio'
    '.ape' = 'APE audio'; '.mid' = 'MIDI music'; '.midi' = 'MIDI music'; '.amr' = 'Voice recording'
    '.m4b' = 'Audiobook'; '.m3u' = 'Playlist'

    # documents
    '.pdf' = 'PDF document'; '.doc' = 'Word document'; '.docx' = 'Word document'
    '.xls' = 'Excel spreadsheet'; '.xlsx' = 'Excel spreadsheet'; '.csv' = 'CSV data'
    '.ppt' = 'PowerPoint'; '.pptx' = 'PowerPoint'; '.txt' = 'Text file'; '.rtf' = 'Rich text'
    '.epub' = 'eBook'; '.mobi' = 'eBook'

    # everything else
    '.zip' = 'Zip archive'; '.rar' = 'RAR archive'; '.7z' = 'Archive'; '.tar' = 'Archive'
    '.gz' = 'Archive'; '.iso' = 'Disc image'; '.exe' = 'Program'; '.msi' = 'Installer'
    '.dll' = 'Program component'; '.bak' = 'Backup file'
}

function Get-Kind {
    param([string]$Ext)
    $e = $Ext.ToLowerInvariant()
    if ($KindMap.ContainsKey($e)) { return $KindMap[$e] }
    if ($e) { return "$($e.TrimStart('.').ToUpperInvariant()) file" }
    return 'File'
}

function Get-Thumb {
    # A small preview so you can see at a glance what the set actually is.
    # Pictures are decoded directly; everything else - video frames, album art,
    # PDF pages, documents - comes from Windows' own thumbnail service.
    param([string]$Path, [string]$Ext)

    if ($ImageExt -contains $Ext) {
        try {
            $bi = New-Object System.Windows.Media.Imaging.BitmapImage
            $bi.BeginInit()
            $bi.UriSource = New-Object System.Uri $Path
            $bi.DecodePixelWidth = 150
            $bi.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
            $bi.CreateOptions = [System.Windows.Media.Imaging.BitmapCreateOptions]::IgnoreColorProfile
            $bi.EndInit()
            $bi.Freeze()
            return $bi
        } catch { }
    }

    $hbm = [IntPtr]::Zero
    try {
        $hbm = [DRD.Thumbs]::GetBitmap($Path, 150)
        if ($hbm -eq [IntPtr]::Zero) { return $null }
        $src = [System.Windows.Interop.Imaging]::CreateBitmapSourceFromHBitmap(
            $hbm, [IntPtr]::Zero, [System.Windows.Int32Rect]::Empty,
            [System.Windows.Media.Imaging.BitmapSizeOptions]::FromEmptyOptions())
        $src.Freeze()
        return $src
    } catch {
        return $null
    } finally {
        if ($hbm -ne [IntPtr]::Zero) { [void][DRD.Thumbs]::DeleteObject($hbm) }
    }
}

function Open-Selected {
    # Opening a file is read-only - it just shows you what you are about to remove.
    param([string]$Path, [switch]$InFolder)
    try {
        if (-not (Test-Path -LiteralPath $Path)) {
            [DRDirect.MsgBox]::Show('That file is no longer there.', 'Duplicate Finder', 'OK', 'Information') | Out-Null
            return
        }
        # "Open file" must always do something visible and never run a program.
        # Only genuinely viewable files (documents, images, media) are opened; and
        # if opening one fails, we still reveal it. Everything else - scripts,
        # programs, archives, packages, unknown types - is shown in its folder, so
        # the button works for every file and can never execute anything.
        $openable = @(
            '.txt','.md','.log','.csv','.tsv','.rtf','.pdf',
            '.doc','.docx','.xls','.xlsx','.ppt','.pptx','.odt','.ods','.odp',
            '.jpg','.jpeg','.png','.gif','.bmp','.webp','.tif','.tiff','.svg','.heic','.ico',
            '.mp3','.wav','.flac','.aac','.ogg','.m4a','.wma',
            '.mp4','.mov','.avi','.mkv','.webm','.wmv','.m4v',
            '.html','.htm','.xml','.json')
        $ext = [System.IO.Path]::GetExtension($Path).ToLowerInvariant()
        $reveal = { Start-Process explorer.exe -ArgumentList "/select,`"$Path`"" }
        if (-not $InFolder -and $openable -contains $ext) {
            try { Start-Process -FilePath $Path } catch { & $reveal }
        } else {
            & $reveal
        }
    } catch {
        [DRDirect.MsgBox]::Show("Could not open that file:`n$($_.Exception.Message)",
            'Duplicate Finder', 'OK', 'Warning') | Out-Null
    }
}

$script:SessionFreed = 0L

function Show-Saved {
    # Slides in a green result panel and counts the freed space up to its total.
    param([long]$Bytes, [int]$Count)

    $script:SessionFreed += $Bytes
    $ui.SavedSub.Text = "$Count duplicate $(if ($Count -eq 1) { 'file' } else { 'files' }) moved to the Recycle Bin. One copy of each was kept."
    $ui.SavedSession.Text = Format-Size $script:SessionFreed
    $ui.SavedPanel.Visibility = 'Visible'
    $ui.Scroller.ScrollToTop()

    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = 'EaseOut'

    $fade = New-Object System.Windows.Media.Animation.DoubleAnimation 0, 1, ([TimeSpan]::FromMilliseconds(320))
    $ui.SavedPanel.BeginAnimation([System.Windows.UIElement]::OpacityProperty, $fade)

    $slide = New-Object System.Windows.Media.Animation.DoubleAnimation -14, 0, ([TimeSpan]::FromMilliseconds(380))
    $slide.EasingFunction = $ease
    $ui.SavedShift.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)

    $back = New-Object System.Windows.Media.Animation.BackEase
    $back.EasingMode = 'EaseOut'
    $back.Amplitude = 0.9
    foreach ($p in @([System.Windows.Media.ScaleTransform]::ScaleXProperty,
            [System.Windows.Media.ScaleTransform]::ScaleYProperty)) {
        $pop = New-Object System.Windows.Media.Animation.DoubleAnimation 0.4, 1, ([TimeSpan]::FromMilliseconds(520))
        $pop.EasingFunction = $back
        $ui.TickPop.BeginAnimation($p, $pop)
    }

    # Count the headline figure up rather than snapping to it. The unit is fixed
    # from the final total first - letting Format-Size pick per frame made the text
    # flip bytes -> KB -> MB mid-count, which reads as flicker.
    $unit = Get-SizeUnit $Bytes
    $steps = 26
    $i = 0
    $countTimer = New-Object System.Windows.Threading.DispatcherTimer
    $countTimer.Interval = [TimeSpan]::FromMilliseconds(28)
    $countTimer.Add_Tick({
            $i++
            if ($i -ge $steps) {
                $ui.SavedBig.Text = "You saved $(Format-Size $Bytes)"
                $countTimer.Stop()
                return
            }
            $t = $i / $steps
            $eased = 1 - [Math]::Pow(1 - $t, 3)
            $shown = $unit.Format -f (($Bytes * $eased) / $unit.Divisor)
            $ui.SavedBig.Text = "You saved $shown"
        }.GetNewClosure())
    $countTimer.Start()
}

function Show-FolderPicker {
    # The stock Windows folder tree looks nothing like the rest of the app,
    # so this is our own picker in the same style.
    param([string]$Start, [switch]$BuildOnly)

    $pxaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="Choose a folder" Width="960" Height="660" MinWidth="760" MinHeight="520"
        WindowStartupLocation="CenterOwner"
        FontFamily="Segoe UI" FontSize="14" TextOptions.TextFormattingMode="Ideal">
  <Window.Background>
    <LinearGradientBrush StartPoint="0,0" EndPoint="0,1">
      <GradientStop Color="#30333E" Offset="0"/>
      <GradientStop Color="#050608" Offset="1"/>
    </LinearGradientBrush>
  </Window.Background>

  <Window.Resources>
    <DropShadowEffect x:Key="DR3DButton" Color="#000000" Direction="270" ShadowDepth="8" BlurRadius="16" Opacity="0.7"/><Visibility x:Key="DR3DParts">Visible</Visibility>
    <Style x:Key="PBtn" TargetType="Button"><Setter Property="Effect" Value="{DynamicResource DR3DButton}"/>
      <Setter Property="Background"><Setter.Value><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#FFE58A" Offset="0"/><GradientStop Color="#F2C24A" Offset="0.45"/><GradientStop Color="#C98A1B" Offset="1"/></LinearGradientBrush></Setter.Value></Setter>
      <Setter Property="Foreground" Value="#1A1204"/>
      <Setter Property="Padding" Value="18,9"/>
      <Setter Property="FontWeight" Value="SemiBold"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Grid RenderTransformOrigin="0.5,0.5">
              <Grid.RenderTransform><ScaleTransform x:Name="sc" ScaleX="1" ScaleY="1"/></Grid.RenderTransform>
              <Border x:Name="b" CornerRadius="6" Background="{TemplateBinding Background}" BorderBrush="{TemplateBinding BorderBrush}" BorderThickness="{TemplateBinding BorderThickness}"
                      Padding="{TemplateBinding Padding}">
                <ContentPresenter HorizontalAlignment="Center" VerticalAlignment="Center"/>
              </Border>
              <Border CornerRadius="6" IsHitTestVisible="False" Visibility="{DynamicResource DR3DParts}" BorderThickness="0,0,0,4" BorderBrush="#55000000"><Border.Background><LinearGradientBrush StartPoint="0,0" EndPoint="0,1"><GradientStop Color="#40FFFFFF" Offset="0"/><GradientStop Color="#00FFFFFF" Offset="0.55"/></LinearGradientBrush></Border.Background></Border>
              <Border x:Name="glow" CornerRadius="6" Background="White" Opacity="0" IsHitTestVisible="False"/>
            </Grid>
            <ControlTemplate.Triggers>
              <EventTrigger RoutedEvent="MouseEnter">
                <BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.05" Duration="0:0:0.13"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.05" Duration="0:0:0.13"/>
                  <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="0.16" Duration="0:0:0.13"/>
                </Storyboard></BeginStoryboard>
              </EventTrigger>
              <EventTrigger RoutedEvent="MouseLeave">
                <BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1" Duration="0:0:0.18"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1" Duration="0:0:0.18"/>
                  <DoubleAnimation Storyboard.TargetName="glow" Storyboard.TargetProperty="Opacity" To="0" Duration="0:0:0.18"/>
                </Storyboard></BeginStoryboard>
              </EventTrigger>
              <EventTrigger RoutedEvent="PreviewMouseLeftButtonDown">
                <BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="0.95" Duration="0:0:0.06"/>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="0.95" Duration="0:0:0.06"/>
                </Storyboard></BeginStoryboard>
              </EventTrigger>
              <EventTrigger RoutedEvent="PreviewMouseLeftButtonUp">
                <BeginStoryboard><Storyboard>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleX" To="1.05" Duration="0:0:0.22">
                    <DoubleAnimation.EasingFunction><BackEase EasingMode="EaseOut" Amplitude="0.6"/></DoubleAnimation.EasingFunction>
                  </DoubleAnimation>
                  <DoubleAnimation Storyboard.TargetName="sc" Storyboard.TargetProperty="ScaleY" To="1.05" Duration="0:0:0.22">
                    <DoubleAnimation.EasingFunction><BackEase EasingMode="EaseOut" Amplitude="0.6"/></DoubleAnimation.EasingFunction>
                  </DoubleAnimation>
                </Storyboard></BeginStoryboard>
              </EventTrigger>
              <Trigger Property="IsEnabled" Value="False">
                <Setter TargetName="b" Property="Background" Value="#3A3A40"/>
                <Setter Property="Foreground" Value="#E4D9B8"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>

    <Style x:Key="PGhost" TargetType="Button" BasedOn="{StaticResource PBtn}">
      <Setter Property="Background" Value="#262A34"/>
      <Setter Property="BorderBrush"><Setter.Value><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#FFF6C9" Offset="0"/><GradientStop Color="#F2C24A" Offset="0.18"/><GradientStop Color="#E3A836" Offset="0.36"/><GradientStop Color="#FFE9A0" Offset="0.52"/><GradientStop Color="#C98A1B" Offset="0.7"/><GradientStop Color="#FFDF85" Offset="1"/></LinearGradientBrush></Setter.Value></Setter>
      <Setter Property="BorderThickness" Value="1.5"/>
      <Setter Property="Foreground" Value="#FFE9A8"/>
    </Style>

    <!-- shortcuts down the left -->
    <Style x:Key="PlaceBtn" TargetType="Button"><Setter Property="Effect" Value="{DynamicResource DR3DButton}"/>
      <Setter Property="Background" Value="Transparent"/>
      <Setter Property="Foreground" Value="#FFF6DC"/>
      <Setter Property="HorizontalContentAlignment" Value="Left"/>
      <Setter Property="Cursor" Value="Hand"/>
      <Setter Property="Padding" Value="12,9"/>
      <Setter Property="Template">
        <Setter.Value>
          <ControlTemplate TargetType="Button">
            <Border x:Name="pb" CornerRadius="6" Background="{TemplateBinding Background}"
                    Padding="{TemplateBinding Padding}" Margin="0,1">
              <ContentPresenter VerticalAlignment="Center"/>
            </Border>
            <ControlTemplate.Triggers>
              <Trigger Property="IsMouseOver" Value="True">
                <Setter TargetName="pb" Property="Background" Value="#3A3E4A"/>
              </Trigger>
            </ControlTemplate.Triggers>
          </ControlTemplate>
        </Setter.Value>
      </Setter>
    </Style>
  </Window.Resources>

  <Grid>
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="Auto"/>
      <RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <Border Grid.Row="0" Padding="24,18" ClipToBounds="True" BorderThickness="0,0,0,3">
      <Border.BorderBrush><LinearGradientBrush StartPoint="0,0" EndPoint="1,1"><GradientStop Color="#FFF6C9" Offset="0"/><GradientStop Color="#F2C24A" Offset="0.18"/><GradientStop Color="#E3A836" Offset="0.36"/><GradientStop Color="#FFE9A0" Offset="0.52"/><GradientStop Color="#C98A1B" Offset="0.7"/><GradientStop Color="#FFDF85" Offset="1"/></LinearGradientBrush></Border.BorderBrush>
      <Border.Background>
        <LinearGradientBrush StartPoint="0,0" EndPoint="1,1">
          <GradientStop Color="#3A3E4B" Offset="0"/>
          <GradientStop Color="#15171D" Offset="0.5"/>
          <GradientStop Color="#050608" Offset="1"/>
        </LinearGradientBrush>
      </Border.Background>
      <StackPanel Orientation="Horizontal">
        <Path Data="M2,5 L9,5 L11.5,8 L22,8 A1.6,1.6 0 0 1 23.6,9.6 L23.6,19.5 A1.6,1.6 0 0 1 22,21.1 L2,21.1 A1.6,1.6 0 0 1 0.4,19.5 L0.4,6.6 A1.6,1.6 0 0 1 2,5 Z"
              Fill="#FFD98A" Stretch="Uniform" Width="38" Height="38"
              VerticalAlignment="Center" Margin="0,0,16,0"/>
        <StackPanel VerticalAlignment="Center">
          <TextBlock Text="CHOOSE A FOLDER" Foreground="#FFD970" FontSize="26" FontWeight="Bold"/>
          <TextBlock Text="Pick where to look for duplicates. Subfolders are included."
                     Foreground="#FFE9A8" FontSize="13" Margin="0,2,0,0"/>
        </StackPanel>
      </StackPanel>
    </Border>

    <Border Grid.Row="1" Background="#15171D" BorderBrush="#D9A93A" BorderThickness="0,0,0,1" Padding="20,12">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="*"/>
        </Grid.ColumnDefinitions>
        <Button x:Name="BtnUp" Grid.Column="0" Style="{StaticResource PGhost}" Margin="0,0,12,0">
          <StackPanel Orientation="Horizontal">
            <TextBlock Text="&#xE74A;" FontFamily="Segoe MDL2 Assets" FontSize="13"
                       VerticalAlignment="Center" Margin="0,0,8,0"/>
            <TextBlock Text="Up" VerticalAlignment="Center"/>
          </StackPanel>
        </Button>
        <TextBox x:Name="TxtPath" Grid.Column="1" Padding="10,8" VerticalContentAlignment="Center"
                 BorderBrush="#D9A93A" Background="#1C1F27" FontSize="13"/>
      </Grid>
    </Border>

    <Grid Grid.Row="2">
      <Grid.ColumnDefinitions>
        <ColumnDefinition Width="250"/>
        <ColumnDefinition Width="*"/>
      </Grid.ColumnDefinitions>

      <Border Grid.Column="0" Background="#1C1F27" BorderBrush="#D9A93A" BorderThickness="0,0,1,0">
        <ScrollViewer VerticalScrollBarVisibility="Auto" Padding="10,12">
          <StackPanel x:Name="Places"/>
        </ScrollViewer>
      </Border>

      <Grid Grid.Column="1">
        <ListBox x:Name="FolderList" BorderThickness="0" Background="Transparent" Padding="12"
                 ScrollViewer.HorizontalScrollBarVisibility="Disabled">
          <ListBox.ItemContainerStyle>
            <Style TargetType="ListBoxItem">
              <Setter Property="Foreground" Value="#FFE9A8"/>
              <Setter Property="Padding" Value="10,9"/>
              <Setter Property="Margin" Value="0,1"/>
              <Setter Property="Cursor" Value="Hand"/>
              <Setter Property="Template">
                <Setter.Value>
                  <ControlTemplate TargetType="ListBoxItem">
                    <Border x:Name="lb" CornerRadius="6" Background="Transparent"
                            Padding="{TemplateBinding Padding}">
                      <ContentPresenter/>
                    </Border>
                    <ControlTemplate.Triggers>
                      <Trigger Property="IsMouseOver" Value="True">
                        <Setter TargetName="lb" Property="Background" Value="#2A2E39"/>
                      </Trigger>
                      <Trigger Property="IsSelected" Value="True">
                        <Setter TargetName="lb" Property="Background" Value="#3A3A42"/>
                        <Setter Property="Foreground" Value="White"/>
                      </Trigger>
                    </ControlTemplate.Triggers>
                  </ControlTemplate>
                </Setter.Value>
              </Setter>
            </Style>
          </ListBox.ItemContainerStyle>
          <ListBox.ItemTemplate>
            <DataTemplate>
              <StackPanel Orientation="Horizontal">
                <Path Data="M2,5 L9,5 L11.5,8 L22,8 A1.6,1.6 0 0 1 23.6,9.6 L23.6,19.5 A1.6,1.6 0 0 1 22,21.1 L2,21.1 A1.6,1.6 0 0 1 0.4,19.5 L0.4,6.6 A1.6,1.6 0 0 1 2,5 Z"
                      Fill="#E8A33D" Stretch="Uniform" Width="20" Height="20"
                      VerticalAlignment="Center" Margin="0,0,12,0"/>
                <TextBlock Text="{Binding Name}" VerticalAlignment="Center" FontSize="14"/>
              </StackPanel>
            </DataTemplate>
          </ListBox.ItemTemplate>
        </ListBox>

        <TextBlock x:Name="EmptyMsg" Text="No subfolders in here." Foreground="#C9BC95"
                   HorizontalAlignment="Center" VerticalAlignment="Center" Visibility="Collapsed"/>
      </Grid>
    </Grid>

    <Border Grid.Row="3" Background="#15171D" BorderBrush="#D9A93A" BorderThickness="0,1,0,0" Padding="20,14">
      <Grid>
        <Grid.ColumnDefinitions>
          <ColumnDefinition Width="*"/>
          <ColumnDefinition Width="Auto"/>
          <ColumnDefinition Width="Auto"/>
        </Grid.ColumnDefinitions>
        <StackPanel Grid.Column="0" VerticalAlignment="Center" Margin="0,0,16,0">
          <TextBlock Text="SEARCHING IN" Foreground="#C9BC95" FontSize="10" FontWeight="Bold"/>
          <TextBlock x:Name="LblChosen" Foreground="#FFF6DC" FontWeight="SemiBold"
                     TextTrimming="CharacterEllipsis"/>
        </StackPanel>
        <Button x:Name="BtnCancelPick" Grid.Column="1" Content="Cancel" Style="{StaticResource PGhost}" Margin="0,0,10,0"/>
        <Button x:Name="BtnUse" Grid.Column="2" Content="Use this folder" Style="{StaticResource PBtn}"/>
      </Grid>
    </Border>
  </Grid>
</Window>
'@

    # WPF event handlers do not run inside this function's scope, so anything
    # they touch has to live at script scope.
    $script:PickerWin = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader ([xml]$pxaml))); if ('DRDirect.Gold' -as [type]) { try { [DRDirect.Gold]::Dress($script:PickerWin) } catch { } }
    $pw = $script:PickerWin
    Set-DR3DFromCleaner $pw

    $p = @{}
    foreach ($n in 'BtnUp', 'TxtPath', 'Places', 'FolderList', 'EmptyMsg',
        'LblChosen', 'BtnCancelPick', 'BtnUse') {
        $p[$n] = $pw.FindName($n)
    }
    $script:PickerUI = $p
    $script:PickerResult = $null

    $current = if ($Start -and (Test-Path -LiteralPath $Start)) { $Start } else { [Environment]::GetFolderPath('UserProfile') }

    $script:PickerGoto = {
        param([string]$Path)
        if (-not $Path) { return }
        if (-not (Test-Path -LiteralPath $Path)) { return }
        $u = $script:PickerUI
        $script:PickerCurrent = (Resolve-Path -LiteralPath $Path).Path
        $u.TxtPath.Text = $script:PickerCurrent
        $u.LblChosen.Text = $script:PickerCurrent
        $items = New-Object System.Collections.ObjectModel.ObservableCollection[object]
        try {
            Get-ChildItem -LiteralPath $script:PickerCurrent -Directory -Force -ErrorAction SilentlyContinue |
            Where-Object { -not ($_.Attributes -band [System.IO.FileAttributes]::System) } |
            Sort-Object Name |
            ForEach-Object { $items.Add([pscustomobject]@{ Name = $_.Name; Path = $_.FullName }) }
        } catch { }
        $u.FolderList.ItemsSource = $items
        $u.EmptyMsg.Visibility = if ($items.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    }
    $goto = $script:PickerGoto

    # left-hand shortcuts: your own folders first, then the drives
    $places = @(
        @{ Icon = [char]0xE80F; Name = 'Home'; Path = [Environment]::GetFolderPath('UserProfile') }
        @{ Icon = [char]0xE7F4; Name = 'Desktop'; Path = [Environment]::GetFolderPath('Desktop') }
        @{ Icon = [char]0xE8A5; Name = 'Documents'; Path = [Environment]::GetFolderPath('MyDocuments') }
        @{ Icon = [char]0xE896; Name = 'Downloads'; Path = (Join-Path $env:USERPROFILE 'Downloads') }
        @{ Icon = [char]0xEB9F; Name = 'Pictures'; Path = [Environment]::GetFolderPath('MyPictures') }
        @{ Icon = [char]0xE8D6; Name = 'Music'; Path = [Environment]::GetFolderPath('MyMusic') }
        @{ Icon = [char]0xE714; Name = 'Videos'; Path = [Environment]::GetFolderPath('MyVideos') }
    )
    # Cloud shortcuts, from the shared detector so the picker and the include
    # checkboxes can never disagree about what is installed.
    try {
        $cloudFound = Get-DRCloudServices
        foreach ($name in $cloudFound.Keys) {
            $places += @{ Icon = [char]0xE753; Name = $name; Path = $cloudFound[$name][0] }
        }
    } catch { }

    function Add-Place {
        param($Icon, $Name, $Path, $Sub)
        $b = New-Object System.Windows.Controls.Button
        $b.Style = $pw.FindResource('PlaceBtn')
        $sp = New-Object System.Windows.Controls.StackPanel
        $sp.Orientation = 'Horizontal'
        $ic = New-Object System.Windows.Controls.TextBlock
        $ic.Text = [string]$Icon
        $ic.FontFamily = New-Object System.Windows.Media.FontFamily 'Segoe MDL2 Assets'
        $ic.FontSize = 16
        $ic.Foreground = $pw.FindResource([System.Windows.SystemColors]::HighlightBrushKey)
        $ic.Foreground = [System.Windows.Media.Brushes]::Gold
        $ic.VerticalAlignment = 'Center'
        $ic.Margin = '0,0,12,0'
        $tx = New-Object System.Windows.Controls.TextBlock
        $tx.Text = $Name
        $tx.VerticalAlignment = 'Center'
        $sp.Children.Add($ic) | Out-Null
        $sp.Children.Add($tx) | Out-Null
        if ($Sub) {
            $tx.Text = $Name
            $tx.FontWeight = 'SemiBold'
        }
        $b.Content = $sp
        $b.Tag = $Path
        $b.Add_Click({ & $script:PickerGoto $this.Tag })
        $p.Places.Children.Add($b) | Out-Null
    }

    foreach ($pl in $places) {
        if ($pl.Path -and (Test-Path -LiteralPath $pl.Path)) {
            Add-Place -Icon $pl.Icon -Name $pl.Name -Path $pl.Path
        }
    }

    $sep = New-Object System.Windows.Controls.TextBlock
    $sep.Text = 'THIS PC'
    $sep.FontSize = 10
    $sep.FontWeight = 'Bold'
    $sep.Foreground = [System.Windows.Media.Brushes]::Khaki
    $sep.Margin = '12,16,0,6'
    $p.Places.Children.Add($sep) | Out-Null

    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        if (-not $d.IsReady) { continue }
        $label = if ($d.VolumeLabel) { "$($d.Name.TrimEnd('\')) $($d.VolumeLabel)" } else { $d.Name.TrimEnd('\') }
        $free = Format-Size $d.AvailableFreeSpace
        Add-Place -Icon ([char]0xEDA2) -Name "$label  ($free free)" -Path $d.RootDirectory.FullName
    }

    $p.FolderList.Add_MouseDoubleClick({
            $sel = $script:PickerUI.FolderList.SelectedItem
            if ($sel) { & $script:PickerGoto $sel.Path }
        })
    $p.FolderList.Add_SelectionChanged({
            $sel = $script:PickerUI.FolderList.SelectedItem
            if ($sel) { $script:PickerUI.LblChosen.Text = $sel.Path }
        })
    $p.BtnUp.Add_Click({
            $parent = Split-Path -Parent $script:PickerCurrent
            if ($parent) { & $script:PickerGoto $parent }
        })
    $p.TxtPath.Add_KeyDown({
            if ($_.Key -eq 'Return') { & $script:PickerGoto $script:PickerUI.TxtPath.Text.Trim() }
        })
    $p.BtnCancelPick.Add_Click({ $script:PickerWin.DialogResult = $false })
    $p.BtnUse.Add_Click({
            # A highlighted subfolder wins; otherwise take the folder we are in.
            $sel = $script:PickerUI.FolderList.SelectedItem
            $script:PickerResult = if ($sel) { $sel.Path } else { $script:PickerCurrent }
            $script:PickerWin.DialogResult = $true
        })

    & $goto $current
    if ($BuildOnly) { Write-Host 'TestMode: folder picker built OK.'; return $null }
    $pw.Owner = $win
    if ($pw.ShowDialog()) { return $script:PickerResult }
    return $null
}

function Show-DRSummaryFlash {
    <#
        Answers where the person is looking. The line is easy to miss otherwise,
        so it swells briefly and settles - enough to catch the eye without
        turning into something that nags.
    #>
    try {
        $pop = New-Object Windows.Media.Animation.DoubleAnimation
        $pop.From = 1
        $pop.To = 1.12
        $pop.Duration = New-Object Windows.Duration ([TimeSpan]::FromMilliseconds(260))
        $pop.AutoReverse = $true
        $pop.RepeatBehavior = New-Object Windows.Media.Animation.RepeatBehavior (3)
        $pop.EasingFunction = New-Object Windows.Media.Animation.SineEase -Property @{ EasingMode = 'EaseInOut' }
        $ui.SummaryScale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleXProperty, $pop)
        $ui.SummaryScale.BeginAnimation([Windows.Media.ScaleTransform]::ScaleYProperty, $pop)
    } catch { }
}

function Update-Summary {
    $dupCount = 0
    $recoverable = 0L
    foreach ($g in $groups) {
        foreach ($f in $g.Files) {
            if ((-not $f.IsKeeper) -and $f.IsSelected -and (-not $f.IsRemoved)) {
                $dupCount++
                $recoverable += $f.Size
            }
        }
    }
    if ($groups.Count -eq 0) {
        $ui.LblSummary.Text = 'No exact duplicates found.'
    } else {
        $ui.LblSummary.Text = "$($groups.Count) duplicate sets found  -  $dupCount files ticked  -  $(Format-Size $recoverable) will be freed"
    }

    # The same three numbers, read at a glance instead of out of one sentence.
    if ($ui.StatStrip) {
        $ui.StatSets.Text = [string]@($groups).Count
        $ui.StatFiles.Text = [string]$dupCount
        $ui.StatSpace.Text = Format-Size $recoverable
        $ui.StatStrip.Visibility = if (@($groups).Count -gt 0) { 'Visible' } else { 'Collapsed' }
    }
    $ui.AckBox.Visibility = if ($dupCount -gt 0) { 'Visible' } else { 'Collapsed' }
    # Nothing is removed until you have seen the files and ticked the acknowledgement.
    $ui.BtnDelete.IsEnabled = ($dupCount -gt 0) -and ($ui.ChkAck.IsChecked -eq $true)
}

# The five services offered as checkboxes, and the boxes that control them.
$script:DRCloudBoxes = [ordered]@{
    'iCloud'       = 'ChkCloudICloud'
    'Google Drive' = 'ChkCloudGoogle'
    'OneDrive'     = 'ChkCloudOneDrive'
    'Dropbox'      = 'ChkCloudDropbox'
    'MEGA'         = 'ChkCloudMega'
}

function Initialize-DRCloudBoxes {
    <#
        .SYNOPSIS
            Enables the checkbox for each cloud service that is set up on this PC.
        .DESCRIPTION
            A service only has a folder here once its app is installed and signed
            in. Offering a tick box for one that is not would promise a scan that
            cannot happen, so those stay switched off and say why.
    #>
    $found = try { Get-DRCloudServices } catch { [ordered]@{} }
    $script:DRCloudRoots = @{}
    $missing = New-Object System.Collections.Generic.List[string]

    foreach ($name in $script:DRCloudBoxes.Keys) {
        $box = $ui[$script:DRCloudBoxes[$name]]
        if (-not $box) { continue }

        $roots = @()
        foreach ($k in $found.Keys) {
            # "OneDrive" also matches "OneDrive for Business".
            if ($k -eq $name -or $k -like ($name + ' *')) { $roots += @($found[$k]) }
        }

        if ($roots.Count -gt 0) {
            $script:DRCloudRoots[$name] = $roots
            $box.IsEnabled = $true
            $box.Tag = $name
            $box.ToolTip = "Off by default. Online-only files are not kept on this PC, so ticking this downloads every one from $name to compare it." +
                           [Environment]::NewLine + ($roots -join [Environment]::NewLine)
        } else {
            $box.IsChecked = $false
            $box.IsEnabled = $false
            $box.Opacity = 0.45
            $box.ToolTip = "$name is not installed on this PC. Install the $name app for Windows and sign in, then reopen the Duplicate Finder. Signing in on the website is not enough - the app is what puts the files on this PC."
            $missing.Add($name)
        }
    }

    if ($ui.LblCloudHint) {
        # "Signed in" is not the test - a website login puts nothing on this PC.
        # The service's own Windows app has to be installed and syncing before
        # there are any files here to compare.
        $ui.LblCloudHint.Text = if ($missing.Count -eq 0) { '' }
            elseif ($missing.Count -eq $script:DRCloudBoxes.Count) {
                'None of these are installed on this PC. Install the app for a service and sign in - signing in on its website is not enough.'
            } else {
                'Not installed on this PC: ' + ($missing -join ', ')
            }
    }
}

function Set-DRCloudFolderTarget {
    <#
        .SYNOPSIS
            Points the scan at a service's folder when its box is ticked.
        .DESCRIPTION
            Ticking a cloud service is a statement of intent: those are the files
            the person wants looked at. If the folder box is still somewhere that
            has nothing to do with that service, move it there rather than run a
            scan that can only come back empty. An existing choice inside that
            service is left alone.
    #>
    param([string]$Service)

    if (-not $script:DRCloudRoots.ContainsKey($Service)) { return }
    $roots = @($script:DRCloudRoots[$Service])
    if ($roots.Count -eq 0) { return }

    $current = [string]$ui.TxtFolder.Text
    foreach ($r in $roots) {
        if ($current -and $current.StartsWith($r, [StringComparison]::OrdinalIgnoreCase)) { return }
    }

    $target = $roots[0]
    # Google Drive mounts a whole drive; the person's own files live in My Drive.
    $myDrive = Join-Path $target 'My Drive'
    if ((Test-Path -LiteralPath $myDrive) -and ($target -match '^[A-Za-z]:\?$')) { $target = $myDrive }

    $ui.TxtFolder.Text = $target
}

function Initialize-DRDriveBoxes {
    <#
        .SYNOPSIS
            One tick box per drive on this PC, so other drives can be scanned too.
        .DESCRIPTION
            Off by default. A ticked drive is scanned alongside the folder and any
            ticked cloud services; the same protected-location rules apply to it.
    #>
    $script:DRDriveBoxes = New-Object System.Collections.Generic.List[object]
    if (-not $ui.DrivePanel) { return }
    $ui.DrivePanel.Children.Clear()
    foreach ($d in [System.IO.DriveInfo]::GetDrives()) {
        try {
            if (-not $d.IsReady) { continue }
            if ($d.DriveType -notin 'Fixed', 'Removable', 'Network') { continue }
            $letter = $d.Name.TrimEnd('\')
            $label = if ($d.VolumeLabel) { "$letter $($d.VolumeLabel)" } else { $letter }
            $box = New-Object System.Windows.Controls.CheckBox
            $box.Content = $label
            $box.Tag = $d.RootDirectory.FullName
            $box.VerticalAlignment = 'Center'
            $box.Margin = '0,0,14,0'
            $box.Foreground = New-Object System.Windows.Media.SolidColorBrush ([System.Windows.Media.ColorConverter]::ConvertFromString('#FFE9A8'))
            $box.ToolTip = "Scan all of $letter as well. $(Format-Size $d.TotalFreeSpace) free of $(Format-Size $d.TotalSize)."
            $ui.DrivePanel.Children.Add($box) | Out-Null
            $script:DRDriveBoxes.Add($box)
        } catch { }
    }
}

function Get-DRScanRoots {
    <#
        Everything the person asked to be scanned: the folder box, each ticked
        cloud service and each ticked drive. A folder already inside another
        one on the list is dropped so no file is counted twice.
    #>
    param([string]$Folder)
    $all = New-Object System.Collections.Generic.List[string]
    if (-not [string]::IsNullOrWhiteSpace($Folder)) { $all.Add($Folder) }
    foreach ($r in @(Get-TickedCloudRoots)) {
        # Google Drive mounts a whole drive; the person's own files live in My Drive.
        $myDrive = Join-Path $r 'My Drive'
        if (($r -match '^[A-Za-z]:\?$') -and (Test-Path -LiteralPath $myDrive)) { $r = $myDrive }
        $all.Add($r)
    }
    foreach ($box in $script:DRDriveBoxes) {
        if ($box.IsChecked -eq $true) { $all.Add([string]$box.Tag) }
    }

    $full = @($all | Where-Object { Test-Path -LiteralPath $_ } |
        ForEach-Object { [System.IO.Path]::GetFullPath($_).TrimEnd('\') + '\' } |
        Sort-Object Length)
    $keep = New-Object System.Collections.Generic.List[string]
    foreach ($p in $full) {
        $inside = $false
        if ($ui.ChkSub.IsChecked) {
            foreach ($k in $keep) { if ($p.StartsWith($k, [StringComparison]::OrdinalIgnoreCase)) { $inside = $true; break } }
        } else {
            foreach ($k in $keep) { if ($p -ieq $k) { $inside = $true; break } }
        }
        if (-not $inside) { $keep.Add($p) }
    }
    # Drive roots stay as "D:\"; every other folder goes back without the slash.
    return @($keep | ForEach-Object { if ($_ -match '^[A-Za-z]:\\$') { $_ } else { $_.TrimEnd('\') } })
}

function Get-TickedCloudRoots {
    <# Folders for the ticked services only. Nothing else is ever downloaded. #>
    $roots = New-Object System.Collections.Generic.List[string]
    foreach ($name in $script:DRCloudBoxes.Keys) {
        $box = $ui[$script:DRCloudBoxes[$name]]
        if (-not $box -or -not $box.IsChecked) { continue }
        if (-not $script:DRCloudRoots.ContainsKey($name)) { continue }
        foreach ($r in $script:DRCloudRoots[$name]) { $roots.Add($r) }
    }
    return @($roots)
}

function Get-MinBytes {
    # Two choices only: skip the small stuff, or take everything. Anything
    # under 100KB is noise - a thousand duplicate icons free a couple of
    # megabytes and bury the photos and videos worth finding.
    switch ($ui.CmbMin.SelectedIndex) {
        0 { 100KB }
        1 { 1 }
        default { 100KB }
    }
}

function Show-Results {
    param($Results)
    $groups.Clear()
    $sorted = @($Results | Sort-Object { - ($_.Size * ($_.Files.Count - 1)) })
    foreach ($r in $sorted) {
        $g = New-Object DRD.DupGroup
        $waste = $r.Size * ($r.Files.Count - 1)
        $g.HeaderText = "$($r.Files.Count) IDENTICAL COPIES  -  $(Format-Size $r.Size) each"
        $g.SizeText = Format-Size $r.Size
        $g.WasteText = "$(Format-Size $waste) wasted"
        $g.HashText = "SHA-256 $($r.Hash.Substring(0,32))...  -  verified byte-for-byte"
        $g.Waste = $waste

        $first = $r.Files[0]
        $ext = [System.IO.Path]::GetExtension($first.Name)
        $g.KindText = "$(Get-Kind $ext)  -  $($first.Name)"
        $g.NoPreviewGlyph = if ($ext) { $ext.TrimStart('.').ToUpperInvariant() } else { 'FILE' }
        $thumb = Get-Thumb -Path $first.FullName -Ext $ext.ToLowerInvariant()
        if ($thumb) { $g.Preview = $thumb; $g.HasPreview = $true }
        foreach ($f in $r.Files) {
            $d = New-Object DRD.DupFile
            $d.FullPath = $f.FullName
            $d.FileName = $f.Name
            $d.Folder = $f.DirectoryName
            $d.Size = $f.Length
            $d.SizeText = Format-Size $f.Length
            $d.Modified = $f.LastWriteTime.ToString('dd MMM yyyy HH:mm')
            $d.IsKeeper = ($f.FullName -eq $r.Keeper)
            $d.IsSelected = -not $d.IsKeeper
            $d.add_PropertyChanged({ Update-Summary })
            $g.Files.Add($d)
        }
        $groups.Add($g)
    }
    $ui.ChkAck.IsChecked = $false
    $ui.EmptyState.Visibility = if ($groups.Count -eq 0) { 'Visible' } else { 'Collapsed' }
    if (($groups.Count -eq 0) -and $ui.ScanDone) { $ui.ScanDone.Visibility = 'Collapsed' }
    if ($groups.Count -eq 0) {
        $ui.EmptyTitle.Text = 'No duplicates found'
        $ui.EmptyHint.Text = 'Nothing in that folder is an exact copy of anything else. Try a bigger folder, or lower the size filter.'
    }
    Update-Summary

    # A gentle reveal once the results are in: the numbers count up, the strip and
    # list ease in, and a tick draws itself. Nothing here changes what is shown.
    if ($groups.Count -gt 0) {
        $revealBytes = [long]0
        foreach ($g in $groups) {
            foreach ($f in $g.Files) { if (-not $f.IsKeeper) { $revealBytes += $f.Size } }
        }
        $revealFiles = 0
        foreach ($g in $groups) { $revealFiles += ($g.Files.Count - 1) }
        Invoke-DRScanReveal -Sets $groups.Count -Files $revealFiles -Bytes $revealBytes
    }
}

# Counts the three headline numbers up from zero, eases the summary strip and the
# results list into view, then draws the 'Scan complete' tick with a small bounce.
function Invoke-DRScanReveal {
    param([int]$Sets, [int]$Files, [long]$Bytes)
    if (-not $ui.StatStrip) { return }
  try {
    Add-Type -AssemblyName PresentationCore | Out-Null
    $ease = New-Object System.Windows.Media.Animation.CubicEase
    $ease.EasingMode = 'EaseOut'

    # Fade + slide the summary strip and the results list.
    foreach ($el in @($ui.StatStrip, $ui.GroupList)) {
        if (-not $el) { continue }
        $tt = New-Object System.Windows.Media.TranslateTransform
        $tt.Y = 18
        $el.RenderTransform = $tt
        $fade = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 1, ([Windows.Duration]([TimeSpan]::FromMilliseconds(450))))
        $slide = New-Object System.Windows.Media.Animation.DoubleAnimation(18, 0, ([Windows.Duration]([TimeSpan]::FromMilliseconds(600))))
        $slide.EasingFunction = $ease
        $fade.EasingFunction = $ease
        $el.BeginAnimation([Windows.UIElement]::OpacityProperty, $fade)
        $tt.BeginAnimation([System.Windows.Media.TranslateTransform]::YProperty, $slide)
    }

    # Count the three numbers up from zero (Text is not a double, so drive it by timer).
    # Values are captured into the tick via GetNewClosure so the built (StrictMode)
    # exe never trips over an unset script-scope variable.
    $revealStart = [DateTime]::Now
    $rSets = [int]$Sets
    $rFiles = [int]$Files
    $rBytes = [long]$Bytes
    $countTimer = New-Object System.Windows.Threading.DispatcherTimer
    $countTimer.Interval = [TimeSpan]::FromMilliseconds(16)
    $countTimer.Add_Tick({
            $t = ([DateTime]::Now - $revealStart).TotalMilliseconds / 1200
            if ($t -ge 1) { $t = 1 }
            $e = 1 - [math]::Pow(1 - $t, 3)
            $ui.StatSets.Text = [string][int][math]::Round($rSets * $e)
            $ui.StatFiles.Text = [string][int][math]::Round($rFiles * $e)
            $ui.StatSpace.Text = Format-Size ([long][math]::Round($rBytes * $e))
            if ($t -ge 1) { $this.Stop() }
        }.GetNewClosure())
    $countTimer.Start()

    # The 'Scan complete' tick: fade the badge in, draw the tick, then a soft bounce.
    if ($ui.ScanDone) {
        $s = if ($Sets -ne 1) { 's' } else { '' }
        $ui.ScanDoneSub.Text = "$(Format-Size $Bytes) can be reclaimed across $Sets set$s."
        $ui.ScanDone.Visibility = 'Visible'

        $badgeFade = New-Object System.Windows.Media.Animation.DoubleAnimation(0, 1, ([Windows.Duration]([TimeSpan]::FromMilliseconds(260))))
        $badgeFade.EasingFunction = $ease
        $ui.ScanDone.BeginAnimation([Windows.UIElement]::OpacityProperty, $badgeFade)

        $draw = New-Object System.Windows.Media.Animation.DoubleAnimation(9, 0, ([Windows.Duration]([TimeSpan]::FromMilliseconds(340))))
        $draw.BeginTime = [TimeSpan]::FromMilliseconds(220)
        $draw.EasingFunction = $ease
        $ui.ScanDoneTick.BeginAnimation([System.Windows.Shapes.Shape]::StrokeDashOffsetProperty, $draw)

        $bounce = New-Object System.Windows.Media.Animation.DoubleAnimationUsingKeyFrames
        $bk = New-Object System.Windows.Media.Animation.CubicEase; $bk.EasingMode = 'EaseOut'
        $bounce.KeyFrames.Add((New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame(1.0, ([Windows.Media.Animation.KeyTime][TimeSpan]::FromMilliseconds(520)))))
        $bounce.KeyFrames.Add((New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame(1.05, ([Windows.Media.Animation.KeyTime][TimeSpan]::FromMilliseconds(640)), $bk)))
        $bounce.KeyFrames.Add((New-Object System.Windows.Media.Animation.EasingDoubleKeyFrame(1.0, ([Windows.Media.Animation.KeyTime][TimeSpan]::FromMilliseconds(760)), $bk)))
        $ui.ScanDoneScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleXProperty, $bounce)
        $ui.ScanDoneScale.BeginAnimation([System.Windows.Media.ScaleTransform]::ScaleYProperty, $bounce.Clone())
    }
  } catch { }
}

$timer.Add_Tick({
        if ($state.ContainsKey('Status')) {
            $ui.LblSummary.Text = [string]$state['Status']
            # Say the same thing next to the spinner, where they are looking.
            try { $ui.ScanBusyHint.Text = [string]$state['Status'] } catch { }
        }
        if ($state.ContainsKey('Total') -and [int]$state['Total'] -gt 0) {
            $ui.Bar.IsIndeterminate = $false
            $ui.Bar.Maximum = [int]$state['Total']
            $ui.Bar.Value = [int]$state['Progress']
        } else {
            $ui.Bar.IsIndeterminate = $true
        }

        if (-not $state['Done']) { return }

        $timer.Stop()
        try { $script:ps.EndInvoke($script:handle) } catch { }
        if ($script:DRSearchingSign) { $script:DRSearchingSign.Dispose(); $script:DRSearchingSign = $null }
        try { $script:ps.Dispose(); $script:runspace.Close() } catch { }

        Set-Busy $false
        $ui.Bar.Visibility = 'Collapsed'

        if ($state.ContainsKey('Error') -and $state['Error']) {
            $ui.LblSummary.Text = "Scan failed: $($state['Error'])"
            return
        }
        if ($state['Cancel']) {
            $ui.LblSummary.Text = 'Scan stopped.'
            if ($ui.StatStrip) { $ui.StatStrip.Visibility = 'Collapsed' }
            if ($ui.ScanDone) { $ui.ScanDone.Visibility = 'Collapsed' }
            return
        }
        Show-Results $state['Results']

        # Say plainly what was left out of the comparison, and why.
        $cloud = [int]$state['CloudSkipped']
        if ($cloud -gt 0) {
            $ui.CloudNote.Visibility = 'Visible'
            if (@(Get-TickedCloudRoots).Count -gt 0) {
                $ui.CloudNoteText.Text = "$cloud cloud files were included in this scan. Any that were online-only had to be downloaded to be compared."
            } else {
                $ui.CloudNoteText.Text = "$cloud cloud files were skipped - they are not stored on this PC, so checking them would download every one. Tick 'Include OneDrive / Google Drive / iCloud files' above to compare them anyway."
            }
        }
    })

# The Open file / Show in folder buttons live inside a template, so catch their
# clicks as they bubble up and use the row they came from.
$ui.GroupList.AddHandler(
    [System.Windows.Controls.Button]::ClickEvent,
    [System.Windows.RoutedEventHandler] {
        param($sender, $e)
        $btn = $e.OriginalSource -as [System.Windows.Controls.Button]
        if (-not $btn) { return }
        $row = $btn.DataContext -as [DRD.DupFile]
        if (-not $row) { return }
        switch ([string]$btn.Tag) {
            'view' { Open-Selected -Path $row.FullPath }
            'folder' { Open-Selected -Path $row.FullPath -InFolder }
        }
    })

function Get-ChosenExts {
    # Empty set = no filtering at all, which is what "Everything" means.
    $set = New-Object System.Collections.Generic.HashSet[string]
    if ($ui.ChipAll.IsChecked) { return , $set }
    $map = @{ ChipPic = 'Pic'; ChipVid = 'Vid'; ChipAud = 'Aud'; ChipDoc = 'Doc'; ChipArc = 'Arc' }
    foreach ($name in $map.Keys) {
        if ($ui[$name].IsChecked) {
            foreach ($e in $TypeSets[$map[$name]]) { [void]$set.Add($e) }
        }
    }
    return , $set
}

$script:ChipLock = $false

function Update-Chips {
    # Reads back what is ticked and says what it means for the scan.
    if ($script:ChipLock) { return }
    $picked = @(@('ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') |
        Where-Object { $ui[$_].IsChecked })

    if ($ui.ChipAll.IsChecked -or $picked.Count -eq 0) {
        $script:ChipLock = $true
        $ui.ChipAll.IsChecked = $true
        foreach ($c in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') { $ui[$c].IsChecked = $false }
        $script:ChipLock = $false
        $ui.LblChips.Text = 'every file type - the most thorough, and the slowest'
    } else {
        $count = (Get-ChosenExts).Count
        $ui.LblChips.Text = "$count file types - much faster than scanning everything"
    }
}

foreach ($chip in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') {
    # Picking a type turns off Everything.
    $ui[$chip].Add_Checked({
            if ($script:ChipLock) { return }
            $script:ChipLock = $true
            $ui.ChipAll.IsChecked = $false
            $script:ChipLock = $false
            Update-Chips
        })
    $ui[$chip].Add_Unchecked({ Update-Chips })
}

$ui.ChipAll.Add_Checked({ Update-Chips })
$ui.ChipAll.Add_Unchecked({ Update-Chips })
$ui.ChipAll.IsChecked = $true
Update-Chips

# A trial looks through one category, not everything. Once a category has been
# scanned it stays fixed, so closing and reopening does not hand out another.
$script:DRTrial = [bool]$TrialMode
if (-not $script:DRTrial -and $script:DRUpdaterLoaded) {
    try { $script:DRTrial = Test-DRTrialMode } catch { $script:DRTrial = $false }
}
if ($script:DRTrial) {
    $ui.TrialBadge.Visibility = 'Visible'
    $script:ChipLock = $true
    $ui.ChipAll.IsChecked = $false
    $ui.ChipAll.IsEnabled = $false
    $ui.ChipAll.Opacity = 0.4

    $taken = Get-DRTrialValue 'category'
    $map = @{ Pic = 'ChipPic'; Vid = 'ChipVid'; Aud = 'ChipAud'; Doc = 'ChipDoc'; Arc = 'ChipArc' }
    foreach ($c in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') { $ui[$c].IsChecked = $false }

    if ($taken -and $map.ContainsKey($taken)) {
        # Already chosen on an earlier run - lock to it.
        $ui[$map[$taken]].IsChecked = $true
        foreach ($c in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') {
            if ($c -ne $map[$taken]) { $ui[$c].IsEnabled = $false; $ui[$c].Opacity = 0.4 }
        }
        $ui.LblChips.Text = 'Free try - you picked this category already.'
    } else {
        $ui[$map['Pic']].IsChecked = $true
        $ui.LblChips.Text = 'Free try - pick one category, then press Scan.'
    }
    $script:ChipLock = $false

    # Only one may be ticked at a time while on trial.
    foreach ($chip in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') {
        $ui[$chip].Add_Checked({
                if ($script:ChipLock) { return }
                $script:ChipLock = $true
                $chosen = $this.Name
                foreach ($c in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') {
                    if ($c -ne $chosen) { $ui[$c].IsChecked = $false }
                }
                $script:ChipLock = $false
            })
    }

    # Reaching for a second category is the try running out.
    foreach ($chip in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') {
        $ui[$chip].Add_MouseDoubleClick({ })
    }
    $ui.ChipAll.Add_MouseLeftButtonDown({
            if ($script:DRTrial) {
                $_.Handled = $true
                if ((Show-DRActivation 'expired' 'Duplicate Finder') -eq 'activated') {
                    $ui.LblChips.Text = 'Activated. Reopen the Duplicate Finder to use every category.'
                }
            }
        })
}

# Trial countdown: the same "X days left" the Cleaner shows, in the badge here.
# A timed trial with full access still counts down, so this runs whether or not
# this session is a limited free try.
try {
    $left = if ($script:DRUpdaterLoaded) { Get-DRDaysLeft } else { $null }
    if ($null -ne $left -and $left -ge 0 -and $left -le 21) {
        $ui.TrialBadgeText.Text =
            if     ($left -eq 0) { 'TRIAL ENDS TODAY' }
            elseif ($left -eq 1) { 'TRIAL - 1 DAY LEFT' }
            else                 { "TRIAL - $left DAYS LEFT" }
        $ui.TrialBadge.Visibility = 'Visible'
    }
} catch { }

# On a narrow window "Back to the Cleaner" goes under the count, so that the
# buttons on the right always have room and nothing covers it.
$win.Add_SizeChanged({
    $narrow = $win.ActualWidth -lt 1250
    [Windows.Controls.Grid]::SetRow($ui.BtnBack, [int]$narrow)
    [Windows.Controls.Grid]::SetColumn($ui.BtnBack, [int](-not $narrow))
    $ui.BtnBack.Margin = if ($narrow) { [Windows.Thickness]::new(0, 8, 0, 0) } else { [Windows.Thickness]::new(10, 0, 0, 0) }
    $ui.LblSummary.MaxWidth = if ($narrow) { 240 } else { 300 }
})
$ui.ChkAck.Add_Checked({ Update-Summary })
$ui.ChkAck.Add_Unchecked({ Update-Summary })

# Activated copies grey the button out; a copy waiting for a code pulses gold,
# because that is the one moment someone needs to find it.
function Update-DRActivateLook {
    try {
        $needs = $false
        if ($script:DRUpdaterLoaded) { $needs = Test-DRNeedsActivation }
        if ($needs) {
            $ui.BtnActivate.IsEnabled = $true
            $ui.BtnActivate.Opacity = 1
            $ui.BtnActivate.Content = 'Activate'
            $ui.BtnActivate.ToolTip = 'Enter the code DRDirect sent you.'
            $brush = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0xC9,0x8A,0x1B))
            $ui.BtnActivate.Background = $brush
            $ui.BtnActivate.Foreground = New-Object Windows.Media.SolidColorBrush ([Windows.Media.Color]::FromRgb(0x1A,0x12,0x04))
            $blink = New-Object Windows.Media.Animation.ColorAnimation
            $blink.From = [Windows.Media.Color]::FromRgb(0xC9,0x8A,0x1B)
            $blink.To   = [Windows.Media.Color]::FromRgb(0xFF,0xE9,0xA0)
            $blink.Duration = New-Object Windows.Duration ([TimeSpan]::FromMilliseconds(750))
            $blink.AutoReverse = $true
            $blink.RepeatBehavior = [Windows.Media.Animation.RepeatBehavior]::Forever
            $brush.BeginAnimation([Windows.Media.SolidColorBrush]::ColorProperty, $blink)
        } else {
            # Left readable and clickable. This is where someone goes to hand
            # over a code before their licence lapses, so hiding it until the
            # copy has already expired is exactly the wrong way round. It says
            # "nothing to do" when pressed, which is an answer, not a dead end.
            $ui.BtnActivate.IsEnabled = $true
            $ui.BtnActivate.Opacity = 1
            if ($script:DRUpdaterLoaded) { $ui.BtnActivate.Content = 'Activated' }
            $ui.BtnActivate.ToolTip = 'This copy is activated. Enter a new code here to extend it.'
            try {
                $ui.BtnActivate.ClearValue([Windows.Controls.Control]::BackgroundProperty)
                $ui.BtnActivate.ClearValue([Windows.Controls.Control]::ForegroundProperty)
            } catch { }
        }
    } catch { }
}

$ui.BtnBack.Add_Click({
    # Brings the Cleaner's window forward, then steps aside (its Open Duplicate Finder button brings this one back).
    try {
        if (-not ('DRBackToCleaner' -as [type])) {
            Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Text;
public static class DRBackToCleaner {
    private delegate bool EnumProc(IntPtr window, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumProc callback, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool IsWindowVisible(IntPtr window);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetWindowText(IntPtr window, StringBuilder text, int max);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr window, out uint processId);
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr window, int command);
    [DllImport("user32.dll")] public static extern bool SetForegroundWindow(IntPtr window);
    [DllImport("user32.dll")] public static extern bool IsIconic(IntPtr window);

    // The Cleaner's main window is found by its exact title, whatever its rights; a minimised one counts too.
    public static IntPtr Find(string title, uint ownProcess) {
        IntPtr found = IntPtr.Zero;
        EnumWindows(delegate (IntPtr window, IntPtr lParam) {
            if (!IsWindowVisible(window)) return true;
            StringBuilder text = new StringBuilder(256);
            GetWindowText(window, text, text.Capacity);
            if (text.ToString() != title) return true;
            uint processId;
            GetWindowThreadProcessId(window, out processId);
            if (processId == ownProcess) return true;
            found = window;
            return false;
        }, IntPtr.Zero);
        return found;
    }
}
'@
        }
        $cleaner = [DRBackToCleaner]::Find('DRDirect PC Cleaner', [uint32]$PID)
        if ($cleaner -ne [IntPtr]::Zero) {
            if ([DRBackToCleaner]::IsIconic($cleaner)) { [void][DRBackToCleaner]::ShowWindow($cleaner, 9) }
            [void][DRBackToCleaner]::SetForegroundWindow($cleaner)
            # Close rather than hide: on a less powerful PC the Cleaner only allows a few tools open at once,
            # and a hidden Duplicate Finder would still count. The Cleaner's button opens it again.
            $win = [System.Windows.Window]::GetWindow($ui.BtnBack)
            if ($script:handle -and -not $script:handle.IsCompleted) {
                $answer = [DRDirect.MsgBox]::Show($win, ('A search is still running.' + [Environment]::NewLine + [Environment]::NewLine +
                    'Stop it and close the Duplicate Finder? (No = keep it running in the background)'), 'DRDirect Duplicate Finder', 'YesNo', 'Question')
                if ($answer -ne 'Yes') { try { $win.WindowState = [System.Windows.WindowState]::Minimized } catch { }; return }
                try { $script:ps.Stop() } catch { }
            }
            try { $win.Close() } catch { }
            return
        }
    } catch {
        [DRDirect.MsgBox]::Show("Could not switch to the Cleaner: $($_.Exception.Message)",
            'DRDirect Duplicate Finder', 'OK', 'Information') | Out-Null
        return
    }
    # The Cleaner is closed: start it again from where the Cleaner last said it lives.
    try {
        $cleanerExe = [string](Get-ItemProperty -LiteralPath 'HKCU:\Software\DRDirect\PC Cleaner' -Name 'CleanerExe' -ErrorAction Stop).CleanerExe
        if ($cleanerExe -and (Test-Path -LiteralPath $cleanerExe -PathType Leaf)) {
            # A PyInstaller copy started from inside another one takes itself for its child and fails its parent check.
            $env:PYINSTALLER_RESET_ENVIRONMENT = '1'
            # Through Explorer, so the Cleaner asks for administrator rights itself rather than inheriting this window's.
            Start-Process -FilePath 'explorer.exe' -ArgumentList $cleanerExe | Out-Null
            $ui.LblSummary.Text = 'Opening the Cleaner...'
            if (-not ($script:handle -and -not $script:handle.IsCompleted)) {
                try { [System.Windows.Window]::GetWindow($ui.BtnBack).Close() } catch { }
            }
            return
        }
    } catch { }
    [DRDirect.MsgBox]::Show('The DRDirect Cleaner is not open. Open it from its shortcut.',
        'DRDirect Duplicate Finder', 'OK', 'Information') | Out-Null
})

$ui.BtnActivate.Add_Click({
    # Always available, so a code can be handed over before anything expires.
    if (-not $script:DRUpdaterLoaded) {
        $ui.LblSummary.Text = 'Activation is not available in this copy.'
        return
    }
    # Nothing to activate? Say so, rather than showing an end-of-licence notice
    # to someone whose licence is perfectly good.
    try {
        if (-not (Test-DRNeedsActivation)) {
            [DRDirect.MsgBox]::Show('This copy is activated. Nothing to do.',
                'DRDirect Duplicate Finder', 'OK', 'Information') | Out-Null
            Update-DRActivateLook
            return
        }
    } catch { }

    if ((Show-DRActivation 'expired' 'Duplicate Finder') -eq 'activated') {
        $ui.LblSummary.Text = 'Activated. Close and reopen the Duplicate Finder.'
        Update-DRActivateLook
    }
})

$ui.BtnUpdate.Add_Click({
    # Same here: Update doubles as the place to enter an activation code.
    if ($script:DRUpdaterLoaded) {
        try {
            if (Test-DRNeedsActivation) {
                if ((Show-DRActivation 'expired' 'Duplicate Finder') -eq 'activated') {
                    $ui.LblSummary.Text = 'Activated. Reopen the Duplicate Finder to use every category.'
                }
                return
            }
        } catch { }
    }

    if (-not $script:DRUpdaterLoaded) {
        $ui.LblSummary.Text = 'Updates are not available in this copy.'
        return
    }

    $ui.BtnUpdate.IsEnabled = $false
    $original = $ui.LblSummary.Text
    $ui.LblSummary.Text = 'Checking for updates...'
    try {
        $check = Test-DRUpdateAvailable
        if (-not $check.Available) {
            $ui.LblSummary.Text = $check.Message
            Show-DRSummaryFlash
            # The summary line already tends to say this, so pressing the button
            # looked like it did nothing. Answer where the person is looking.
            [DRDirect.MsgBox]::Show($check.Message, 'DRDirect Duplicate Finder',
                [Windows.MessageBoxButton]::OK, [Windows.MessageBoxImage]::Information) | Out-Null
            return
        }

        $answer = [DRDirect.MsgBox]::Show(
            ($check.Message + [Environment]::NewLine + [Environment]::NewLine + 'Download and install it now?'),
            'DRDirect Duplicate Finder',
            [Windows.MessageBoxButton]::YesNo, [Windows.MessageBoxImage]::Question)
        if ($answer -ne [Windows.MessageBoxResult]::Yes) {
            $ui.LblSummary.Text = $original
            return
        }

        $result = Install-DRUpdate -Manifest $check.Manifest
        if ($result.Success) {
            # This window is running the old script, so the new one starts
            # being used the next time the Duplicate Finder is opened.
            $ui.LblSummary.Text = "Updated to $($result.Version). Close and reopen this window to use it."
        } else {
            $ui.LblSummary.Text = $result.Message
        }
    }
    catch { $ui.LblSummary.Text = "Could not check for updates: $($_.Exception.Message)" }
    finally { $ui.BtnUpdate.IsEnabled = $true }
})

$ui.BtnBrowse.Add_Click({
        $picked = Show-FolderPicker -Start $ui.TxtFolder.Text
        if ($picked) { $ui.TxtFolder.Text = $picked }
    })

$ui.BtnScan.Add_Click({
        # The first trial scan fixes which category the free try covers.
        if ($script:DRTrial -and -not (Get-DRTrialValue 'category')) {
            $chosen = @('ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') |
                Where-Object { $ui[$_].IsChecked } | Select-Object -First 1
            if ($chosen) {
                $short = @{ ChipPic = 'Pic'; ChipVid = 'Vid'; ChipAud = 'Aud'
                            ChipDoc = 'Doc'; ChipArc = 'Arc' }[$chosen]
                Set-DRTrialValue 'category' $short
                foreach ($c in 'ChipPic', 'ChipVid', 'ChipAud', 'ChipDoc', 'ChipArc') {
                    if ($c -ne $chosen) { $ui[$c].IsEnabled = $false; $ui[$c].Opacity = 0.4 }
                }
                $ui.LblChips.Text = 'Free try - this is the category you picked.'
            }
        }

        $root = $ui.TxtFolder.Text.Trim()
        if ($root -and -not (Test-Path -LiteralPath $root)) {
            [DRDirect.MsgBox]::Show("That folder does not exist:`n$root", 'Duplicate Finder',
                'OK', 'Warning') | Out-Null
            return
        }
        $scanRoots = @(Get-DRScanRoots -Folder $root)
        if ($scanRoots.Count -eq 0) {
            [DRDirect.MsgBox]::Show('Choose a folder, or tick a cloud service or a drive to scan.', 'Duplicate Finder',
                'OK', 'Information') | Out-Null
            return
        }

        $groups.Clear()
        $ui.EmptyState.Visibility = 'Collapsed'
        $ui.SavedPanel.Visibility = 'Collapsed'
        $ui.CloudNote.Visibility = 'Collapsed'
        $state.Clear()
        $state['Cancel'] = $false
        $state['Done'] = $false
        $state['Progress'] = 0
        $state['Total'] = 0
        $state['Status'] = 'Starting...'

        Set-Busy $true
        $ui.Bar.IsIndeterminate = $true

        $script:runspace = [runspacefactory]::CreateRunspace()
        $script:runspace.ApartmentState = 'MTA'
        $script:runspace.ThreadOptions = 'ReuseThread'
        $script:runspace.Open()
        $script:ps = [powershell]::Create()
        $script:ps.Runspace = $script:runspace
        $null = $script:ps.AddScript($ScanScript).
            AddArgument($scanRoots).
            AddArgument([long](Get-MinBytes)).
            AddArgument([bool]$ui.ChkSub.IsChecked).
            AddArgument((Get-TickedCloudRoots)).
            AddArgument((Get-ChosenExts)).
            AddArgument($state)
        # Held only while a search runs, so the picture on the Cleaner's button moves for exactly that long.
        try { if (-not $script:DRSearchingSign) { $script:DRSearchingSign = New-Object Threading.Mutex($false, 'Local\DRDirectFindingCopiesNow') } } catch { }
        $script:handle = $script:ps.BeginInvoke()
        $timer.Start()
    })

$ui.BtnCancel.Add_Click({
        $state['Cancel'] = $true
        $ui.LblSummary.Text = 'Stopping...'
    })

$ui.BtnNone.Add_Click({
        foreach ($g in $groups) {
            foreach ($f in $g.Files) { if (-not $f.IsKeeper) { $f.IsSelected = $false } }
        }
        Update-Summary
    })

$ui.BtnDelete.Add_Click({
        $targets = New-Object System.Collections.Generic.List[object]
        foreach ($g in $groups) {
            foreach ($f in $g.Files) {
                if ((-not $f.IsKeeper) -and $f.IsSelected -and (-not $f.IsRemoved)) { $targets.Add($f) }
            }
        }
        if ($targets.Count -eq 0) { return }

        $bytes = 0L
        foreach ($t in $targets) { $bytes += $t.Size }
        $nl = [Environment]::NewLine
        # Show exactly which paths are going, so the confirmation is informed.
        # @() matters: one ticked file gives a bare object, and .Count on it throws.
        $shown = @($targets | Select-Object -First 15)
        $list = ($shown | ForEach-Object { '  ' + $_.FullPath }) -join $nl
        if ($targets.Count -gt $shown.Count) {
            $list += $nl + "  ...and $($targets.Count - $shown.Count) more"
        }

        $msg = "These $($targets.Count) files will be moved to the Recycle Bin:" + $nl + $nl +
        $list + $nl + $nl +
        "Frees $(Format-Size $bytes)." + $nl +
        'One copy of every file is kept - the green KEEP row is never touched.' + $nl +
        'They go to the Recycle Bin, so you can restore any of them.'

        $answer = [DRDirect.MsgBox]::Show($msg, 'Confirm removal', 'YesNo', 'Warning')
        if ($answer -ne 'Yes') { return }

        $ok = 0; $failed = 0; $blocked = 0
        foreach ($t in $targets) {
            if (Test-ProtectedPath $t.FullPath) {
                $t.RowNote = 'Skipped - Windows or program file, not safe to remove'
                $t.IsSelected = $false
                $blocked++
                continue
            }
            try {
                [Microsoft.VisualBasic.FileIO.FileSystem]::DeleteFile(
                    $t.FullPath,
                    [Microsoft.VisualBasic.FileIO.UIOption]::OnlyErrorDialogs,
                    [Microsoft.VisualBasic.FileIO.RecycleOption]::SendToRecycleBin)
                $t.IsRemoved = $true
                $t.IsSelected = $false
                $ok++
            } catch {
                $t.RowNote = "Could not remove: $($_.Exception.Message)"
                $failed++
            }
        }

        $ui.ChkAck.IsChecked = $false
        Update-Summary

        # Only count what actually went.
        $freed = 0L
        foreach ($t in $targets) { if ($t.IsRemoved) { $freed += $t.Size } }
        if ($ok -gt 0) { Show-Saved -Bytes $freed -Count $ok }

        $tail = if ($failed -gt 0) { "  -  $failed could not be removed (in use or protected)" } else { '' }
        if ($blocked -gt 0) { $tail += "  -  $blocked skipped as Windows or program files" }
        $ui.LblSummary.Text = "Moved $ok duplicates to the Recycle Bin, freeing $(Format-Size $freed)$tail"
    })

$win.Add_Closed({
        $state['Cancel'] = $true
        try { $timer.Stop() } catch { }
    })

if ($TestMode) {
    Write-Host 'TestMode: window built OK.'
    $null = Show-FolderPicker -Start ([Environment]::GetFolderPath('UserProfile')) -BuildOnly
    # exercise the chip handlers the way a click does
    $ui.ChipPic.IsChecked = $true
    Write-Host "TestMode: pictures only -> $($ui.LblChips.Text) [$((Get-ChosenExts).Count) exts]"
    $ui.ChipVid.IsChecked = $true
    Write-Host "TestMode: + videos      -> $((Get-ChosenExts).Count) exts"
    $ui.ChipPic.IsChecked = $false
    $ui.ChipVid.IsChecked = $false
    Write-Host "TestMode: none ticked   -> all=$($ui.ChipAll.IsChecked) [$((Get-ChosenExts).Count) exts]"
    Initialize-DRCloudBoxes
    Initialize-DRDriveBoxes
    Write-Host "TestMode: drive boxes   -> $(($script:DRDriveBoxes | ForEach-Object { $_.Content }) -join ', ')"
    if ($script:DRDriveBoxes.Count -gt 0) { $script:DRDriveBoxes[0].IsChecked = $true }
    Write-Host "TestMode: scan roots    -> $((Get-DRScanRoots -Folder $env:USERPROFILE) -join ' | ')"
    if ($script:DRDriveBoxes.Count -gt 0) { $script:DRDriveBoxes[0].IsChecked = $false }
    Update-DRActivateLook
    if (-not $NoShow) {
        try {
            $null = $win.ShowDialog()
        } catch {
            # Say where it broke. "An error occurred" tells nobody anything, and
            # this window runs on machines we cannot poke at.
            $detail = "$($_.Exception.Message)`r`n`r`n$($_.ScriptStackTrace)"
            try {
                $log = Join-Path $env:LOCALAPPDATA 'DRDirect PC Cleaner\Logs\DuplicateFinder_Error.log'
                New-Item -Path (Split-Path -Parent $log) -ItemType Directory -Force | Out-Null
                Add-Content -LiteralPath $log -Value ("[{0}] {1}" -f (Get-Date), $detail)
            } catch { }
            [DRDirect.MsgBox]::Show($detail, 'DRDirect Duplicate Finder', 'OK', 'Error') | Out-Null
        }
    }
    return
}

# Work out which cloud services are signed in before the window is shown, so the
# tick boxes are already right the first time anyone looks at them.
# Which version is running should never be a question.
try {
    $shown = if ($script:DRUpdaterLoaded) { Get-DRInstalledVersion } else { $null }
    # <BUILD-VERSION>
    $script:DRBuildVersion = ''
    # </BUILD-VERSION>
    # The version the update system recorded wins, because it is the one
    # actually running. A copy that has never updated falls back to the
    # number stamped in at build time, so the label is never a guess.
    $ui.VersionText.Text = if ($shown -and "$shown" -ne '0.0.0') { "Version $shown" }
    # The DRDirect logo beside the version, the same one the Cleaner shows.
    try {
        $drLogoBytes = [Convert]::FromBase64String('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')
        $drLogoStream = New-Object System.IO.MemoryStream (, $drLogoBytes)
        $drLogoBmp = New-Object System.Windows.Media.Imaging.BitmapImage
        $drLogoBmp.BeginInit()
        $drLogoBmp.CacheOption = [System.Windows.Media.Imaging.BitmapCacheOption]::OnLoad
        $drLogoBmp.StreamSource = $drLogoStream
        $drLogoBmp.EndInit()
        $drLogoBmp.Freeze()
        $ui.DRLogo.Source = $drLogoBmp
    } catch { }
                           elseif ($script:DRBuildVersion) { "Version $script:DRBuildVersion" }
                           else { 'Version 1.0' }
} catch { }

# List the Duplicate Finder in Windows' installed programs, with the same version
# as the label above. The shared code is in the updater.
if (-not $TestMode -and (Get-Command Register-DRInstalledProduct -ErrorAction SilentlyContinue)) {
    try {
        $listedVersion = ($ui.VersionText.Text -replace '^Version\s+', '').Trim()
        Register-DRInstalledProduct -Product 'Duplicate Finder' -Version $listedVersion
    } catch { }
}

try { Initialize-DRCloudBoxes } catch { }
try { Initialize-DRDriveBoxes } catch { }
Update-DRActivateLook

# The window opens tall enough to show the whole "No scan yet" card, down to its green line. A screen too short
# for that gets a tighter card, then no version line of its own, then no round picture. Bigger text (Ctrl +) counts.
function Show-DRWholeCard {
    try {
        if ($win.WindowState -ne 'Normal') { return }
        $area = [System.Windows.SystemParameters]::WorkArea
        $scroller = $win.FindName('Scroller')
        # Opens wide, so every drive, cloud service and long file name has room. Bigger text needs more width still.
        $wide = [Math]::Min($area.Width * 0.92, 1400 * [Math]::Max(1.0, $script:DRZoom))
        $win.Width = [Math]::Min($area.Width, [Math]::Max($win.ActualWidth, [Math]::Floor($wide)))
        $win.Left = $area.Left + [Math]::Max(0, ($area.Width - $win.Width) / 2)
        foreach ($step in 'grow', 'tighten', 'no version line', 'no picture', 'tightest') {
            if ($step -eq 'tighten') {
                $ui.EmptyState.Padding = New-Object Windows.Thickness 48, 18, 48, 18
                $ui.EmptyState.Margin = New-Object Windows.Thickness 0, 8, 0, 0
            } elseif ($step -eq 'no version line') {
                # Only when the version sits on a line by itself; beside the words it takes no room.
                $kept = $win.FindName('HeaderKept'); $versionBox = $win.FindName('HeaderVersion')
                if ($versionBox.TranslatePoint((New-Object Windows.Point 0, 0), $kept).Y -gt 10) { $versionBox.Visibility = 'Collapsed' }
            } elseif ($step -eq 'tightest') {
                $ui.EmptyState.Padding = New-Object Windows.Thickness 48, 10, 48, 10
                $win.FindName('EmptyPromise').Margin = New-Object Windows.Thickness 0, 8, 0, 0
            } elseif ($step -eq 'no picture') {
                $win.FindName('EmptyIcon').Visibility = 'Collapsed'
            }
            $win.UpdateLayout()
            if ($scroller.ScrollableHeight -lt 1) { break }
            $extra = $scroller.ScrollableHeight * $script:DRZoomBase * $script:DRZoom
            $win.Height = [Math]::Min($area.Height, [Math]::Ceiling($win.ActualHeight + $extra + 2))
            $win.UpdateLayout()
            if ($scroller.ScrollableHeight -lt 1) { break }
        }
        # And tall, so more results show at once.
        $win.Height = [Math]::Max($win.Height, [Math]::Floor([Math]::Min($area.Height * 0.92, 1000 * [Math]::Max(1.0, $script:DRZoom))))
        $win.Top = $area.Top + [Math]::Max(0, ($area.Height - $win.Height) / 2)
        $win.UpdateLayout()
        Set-DRCardFill
    } catch { }
}
# Until the first scan, the card fills the whole results area at any window size.
$script:DRCardFills = $true
function Set-DRCardFill {
    if (-not $script:DRCardFills) { return }
    try {
        $box = $win.FindName('Scroller')
        $ui.EmptyState.MinHeight = [Math]::Max(0, $box.ActualHeight - $box.Padding.Top - $box.Padding.Bottom - $ui.EmptyState.Margin.Top - 2)
    } catch { }
}
$win.FindName('Scroller').Add_SizeChanged({ Set-DRCardFill })
$ui.EmptyState.Add_IsVisibleChanged({
    if (-not $ui.EmptyState.IsVisible -and $win.IsVisible) { $script:DRCardFills = $false; $ui.EmptyState.MinHeight = 0 }
})
$win.Add_Loaded({ Show-DRWholeCard })

$null = $win.ShowDialog()
