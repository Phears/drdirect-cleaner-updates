<#
.SYNOPSIS
    DRDirect End Users - your list of end users and the backups you are holding
    for them. You start a backup on their PC from Owner tools (item 7); this
    window is where you keep the list and watch backups arrive, and it deletes
    each backup on its own once its keep time is up (temporary safety copies).

      DRDirect End Users.txt    - your list of end users (PC ID + name)
      Backup Requests.txt       - backups you have on the way / are holding
#>
Add-Type -AssemblyName PresentationFramework

$ProjectDir   = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
$UsersFile    = Join-Path $ProjectDir 'DRDirect End Users.txt'
$RequestsFile = Join-Path $ProjectDir 'Backup Requests.txt'
$SettingsKey  = 'HKCU:\Software\DRDirect\PC Cleaner\End Users'

$UsersHeader = @'
DRDIRECT PC CLEANER - END USERS  (edited by DRDirect End Users - one per line)
Each line:  PC-ID   # Name - what PC it is
The PC ID is the one the Cleaner already shows for each PC.
---------------------------------------------------------------
'@

$ReqHeader = @'
DRDIRECT PC CLEANER - BACKUP REQUESTS  (edited by DRDirect End Users)
Each line:  PC-ID | where | asked-on | keep-days   # Name
  where = PC (to my PC) or CLOUD (to my cloud).  keep-days = delete after this many days.
---------------------------------------------------------------
'@

$users = New-Object System.Collections.ObjectModel.ObservableCollection[object]
$reqs  = New-Object System.Collections.ObjectModel.ObservableCollection[object]

function Get-Setting([string]$name, [string]$default) {
    try { $v = (Get-ItemProperty -LiteralPath $SettingsKey -Name $name -ErrorAction Stop).$name; if ($null -ne $v -and "$v" -ne '') { return [string]$v } } catch { }
    $default
}
function Set-Setting([string]$name, [string]$value) {
    try { if (-not (Test-Path -LiteralPath $SettingsKey)) { New-Item -Path $SettingsKey -Force | Out-Null }
        Set-ItemProperty -LiteralPath $SettingsKey -Name $name -Value $value } catch { }
}

$DefaultDrop = Join-Path ([Environment]::GetFolderPath('MyDocuments')) 'DRDirect Backups'
$DropFolder  = Get-Setting 'DropFolder'  $DefaultDrop
$CloudFolder = Get-Setting 'CloudFolder' ''
$KeepDays    = [int](Get-Setting 'KeepDays' '30')
if ($KeepDays -lt 1) { $KeepDays = 30 }

function Read-Users {
    $users.Clear()
    if (-not (Test-Path -LiteralPath $UsersFile -PathType Leaf)) { return }
    $past = $false
    foreach ($line in Get-Content -LiteralPath $UsersFile -Encoding UTF8) {
        if ($line -match '^-{10,}') { $past = $true; continue }
        if (-not $past) { continue }
        if ($line -match '^\s*([0-9A-Za-z][0-9A-Za-z\-]{7,})\s*(#\s*(.*))?$') {
            $users.Add([pscustomobject]@{ Id = $Matches[1].ToLowerInvariant(); Name = $Matches[3] })
        }
    }
}
function Save-Users {
    $lines = @($UsersHeader -split "`r?`n")
    foreach ($u in $users) { $lines += ('{0}   # {1}' -f $u.Id, $u.Name) }
    [System.IO.File]::WriteAllLines($UsersFile, $lines, (New-Object System.Text.UTF8Encoding($false)))
}

function Read-Reqs {
    $reqs.Clear()
    if (-not (Test-Path -LiteralPath $RequestsFile -PathType Leaf)) { return }
    $past = $false
    foreach ($line in Get-Content -LiteralPath $RequestsFile -Encoding UTF8) {
        if ($line -match '^-{10,}') { $past = $true; continue }
        if (-not $past) { continue }
        if ($line -match '^\s*([0-9A-Za-z\-]{8,})\s*\|\s*(PC|CLOUD)\s*\|\s*([^\|\#]*?)\s*\|\s*(\d+)\s*(#\s*(.*))?$') {
            $reqs.Add([pscustomobject]@{
                Id = $Matches[1].ToLowerInvariant(); Where = $Matches[2].ToUpperInvariant()
                Asked = $Matches[3].Trim(); Keep = [int]$Matches[4]; Name = $Matches[6]
            })
        }
    }
}
function Save-Reqs {
    $lines = @($ReqHeader -split "`r?`n")
    foreach ($r in $reqs) { $lines += ('{0} | {1} | {2} | {3}   # {4}' -f $r.Id, $r.Where, $r.Asked, $r.Keep, $r.Name) }
    [System.IO.File]::WriteAllLines($RequestsFile, $lines, (New-Object System.Text.UTF8Encoding($false)))
}

function Folder-For($r) { if ($r.Where -eq 'CLOUD') { $CloudFolder } else { $DropFolder } }

# Find backup files for a PC ID in its folder.
function Files-For($r) {
    $folder = Folder-For $r
    if (-not $folder -or -not (Test-Path -LiteralPath $folder)) { return @() }
    @(Get-ChildItem -LiteralPath $folder -Filter '*.drimg' -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -like "*$($r.Id)*" })
}

# Delete arrived backups whose keep time is up, and drop finished rows that have no files left.
function Expire-Old {
    $now = Get-Date
    foreach ($r in @($reqs)) {
        $asked = $null
        try { $asked = [datetime]::ParseExact($r.Asked, 'yyyy-MM-dd HH:mm', [Globalization.CultureInfo]::InvariantCulture) } catch { }
        foreach ($f in (Files-For $r)) {
            # Delete when the keep time has passed, measured from when the backup arrived (file time).
            if (($now - $f.LastWriteTime).TotalDays -ge $r.Keep) {
                try {
                    Remove-Item -LiteralPath $f.FullName -Force -ErrorAction Stop
                    $rec = $f.FullName -replace '\.drimg$', '.recovery'
                    if (Test-Path -LiteralPath $rec) { Remove-Item -LiteralPath $rec -Force -ErrorAction SilentlyContinue }
                } catch { }
            }
        }
    }
}

function Refresh-Arrived {
    Expire-Old
    $now = Get-Date
    foreach ($r in $reqs) {
        $files = Files-For $r
        if ($files.Count) {
            $newest = ($files | Sort-Object LastWriteTime | Select-Object -Last 1)
            $deleteOn = $newest.LastWriteTime.AddDays($r.Keep)
            $r | Add-Member -NotePropertyName Arrived -NotePropertyValue 'Yes - arrived' -Force
            $r | Add-Member -NotePropertyName DeleteOn -NotePropertyValue $deleteOn.ToString('yyyy-MM-dd') -Force
        } else {
            $r | Add-Member -NotePropertyName Arrived -NotePropertyValue 'Not yet' -Force
            $r | Add-Member -NotePropertyName DeleteOn -NotePropertyValue ('after ' + $r.Keep + ' days') -Force
        }
    }
    $ReqGrid.Items.Refresh()
}

[xml]$xaml = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation" xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="DRDirect End Users - backups I am holding" Width="900" Height="640"
        WindowStartupLocation="CenterScreen" Background="#F3F3F3" FontFamily="Segoe UI" FontSize="14">
  <Grid Margin="18">
    <Grid.RowDefinitions>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/>
      <RowDefinition Height="Auto"/><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/>
    </Grid.RowDefinitions>

    <TextBlock Text="End users and the backups I am holding for them" FontSize="20" FontWeight="SemiBold"/>

    <Grid Grid.Row="1" Margin="0,12,0,4">
      <Grid.ColumnDefinitions><ColumnDefinition Width="*"/><ColumnDefinition Width="200"/><ColumnDefinition Width="Auto"/></Grid.ColumnDefinitions>
      <StackPanel><TextBlock Text="PC ID (paste it here)"/><TextBox x:Name="IdBox" Padding="6" Margin="0,3,0,0"/></StackPanel>
      <StackPanel Grid.Column="1" Margin="8,0,0,0"><TextBlock Text="Name"/><TextBox x:Name="NameBox" Padding="6" Margin="0,3,0,0"/></StackPanel>
      <Button x:Name="AddBtn" Grid.Column="2" Margin="8,21,0,0" Padding="16,6" VerticalAlignment="Top" Content="Add"/>
    </Grid>

    <DataGrid x:Name="Grid" Grid.Row="2" Margin="0,8,0,0" AutoGenerateColumns="False" IsReadOnly="True"
              HeadersVisibility="Column" GridLinesVisibility="Horizontal" SelectionMode="Single" RowHeight="32">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="*"/>
        <DataGridTextColumn Header="PC ID" Binding="{Binding Id}" Width="2*"/>
      </DataGrid.Columns>
    </DataGrid>

    <StackPanel Grid.Row="3" Orientation="Horizontal" Margin="0,10,0,0">
      <Button x:Name="RemoveBtn" Padding="16,8" Content="Remove from list"/>
      <TextBlock Text="Keep backups for" VerticalAlignment="Center" Margin="24,0,6,0"/>
      <TextBox x:Name="KeepBox" Width="52" Padding="6" VerticalAlignment="Center"/>
      <TextBlock Text="days (then deleted on their own)" VerticalAlignment="Center" Margin="6,0,0,0"/>
    </StackPanel>

    <TextBlock Grid.Row="4" Margin="0,16,0,0" FontWeight="SemiBold" Text="Backups I am holding"/>
    <DataGrid x:Name="ReqGrid" Grid.Row="5" Margin="0,4,0,0" AutoGenerateColumns="False" IsReadOnly="True"
              HeadersVisibility="Column" GridLinesVisibility="Horizontal" SelectionMode="Single" RowHeight="30">
      <DataGrid.Columns>
        <DataGridTextColumn Header="Name" Binding="{Binding Name}" Width="*"/>
        <DataGridTextColumn Header="Arrived?" Binding="{Binding Arrived}" Width="130"/>
        <DataGridTextColumn Header="Delete on" Binding="{Binding DeleteOn}" Width="150"/>
      </DataGrid.Columns>
    </DataGrid>

    <StackPanel Grid.Row="6" Orientation="Horizontal" Margin="0,10,0,0">
      <Button x:Name="FolderBtn" Padding="16,8" Margin="0,0,10,0" Content="Set my PC folder..."/>
      <Button x:Name="CloudBtn"  Padding="16,8" Margin="0,0,10,0" Content="Set my cloud folder..."/>
      <Button x:Name="RefreshBtn" Padding="16,8" Content="Refresh"/>
    </StackPanel>
  </Grid>
</Window>
'@

$win = [Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $xaml))
$IdBox = $win.FindName('IdBox'); $NameBox = $win.FindName('NameBox'); $AddBtn = $win.FindName('AddBtn')
$Grid = $win.FindName('Grid'); $ReqGrid = $win.FindName('ReqGrid'); $RemoveBtn = $win.FindName('RemoveBtn')
$KeepBox = $win.FindName('KeepBox'); $FolderBtn = $win.FindName('FolderBtn'); $CloudBtn = $win.FindName('CloudBtn'); $RefreshBtn = $win.FindName('RefreshBtn')

Read-Users; Read-Reqs
$Grid.ItemsSource = $users
$ReqGrid.ItemsSource = $reqs
$KeepBox.Text = [string]$KeepDays
Refresh-Arrived

$AddBtn.Add_Click({
    $id = ([string]$IdBox.Text).Trim().ToLowerInvariant()
    if ($id.Length -lt 8) { [System.Windows.MessageBox]::Show('Paste the PC ID first (the one the Cleaner shows).', 'DRDirect End Users') | Out-Null; return }
    if ($users | Where-Object { $_.Id -eq $id }) { [System.Windows.MessageBox]::Show('That PC is already in the list.', 'DRDirect End Users') | Out-Null; return }
    $users.Add([pscustomobject]@{ Id = $id; Name = ([string]$NameBox.Text).Trim() })
    Save-Users; $IdBox.Clear(); $NameBox.Clear()
})

$RemoveBtn.Add_Click({
    $sel = $Grid.SelectedItem
    if (-not $sel) { return }
    if ([System.Windows.MessageBox]::Show("Remove $($sel.Name) from the list?", 'DRDirect End Users', 'YesNo', 'Question') -eq 'Yes') { $users.Remove($sel); Save-Users }
})

$KeepBox.Add_LostFocus({
    $n = 0
    if ([int]::TryParse(([string]$KeepBox.Text).Trim(), [ref]$n) -and $n -ge 1) { $script:KeepDays = $n; Set-Setting 'KeepDays' ([string]$n) }
    else { $KeepBox.Text = [string]$script:KeepDays }
})

function Pick-Folder([string]$title, [string]$start) {
    $dlg = New-Object System.Windows.Forms.FolderBrowserDialog
    $dlg.Description = $title
    if ($start -and (Test-Path -LiteralPath $start)) { $dlg.SelectedPath = $start }
    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) { return $dlg.SelectedPath }
    $null
}
Add-Type -AssemblyName System.Windows.Forms
$FolderBtn.Add_Click({ $p = Pick-Folder 'Where backups to my PC are kept' $script:DropFolder; if ($p) { $script:DropFolder = $p; Set-Setting 'DropFolder' $p; Refresh-Arrived } })
$CloudBtn.Add_Click({ $p = Pick-Folder 'My cloud folder (synced on this PC)' $script:CloudFolder; if ($p) { $script:CloudFolder = $p; Set-Setting 'CloudFolder' $p; Refresh-Arrived } })
$RefreshBtn.Add_Click({ Refresh-Arrived })

$win.ShowDialog() | Out-Null
