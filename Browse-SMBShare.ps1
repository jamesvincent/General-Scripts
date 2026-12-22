#requires -Version 5.1
<#
.SYNOPSIS
    Browse an SMB share with alternative credentials and copy files to this PC.
.DESCRIPTION
    Windows-only, interactive WinForms application. No administrator rights required.
    Creates a temporary mapped drive (not restored on sign-in) and removes that
    mapping when disconnected or closed normally. Optionally remembers credentials
    per share using Windows DPAPI (current Windows user and local computer).
    Windows may refuse alternate credentials if a connection to the same server
    already exists under a different identity (system error 1219).
.EXAMPLE
    powershell.exe -NoProfile -STA -ExecutionPolicy Bypass -File .\Browse-SMBShare.ps1
.EXAMPLE
    powershell.exe -NoProfile -STA -File .\Browse-SMBShare.ps1 -SMBPath '\\server\share' -Username 'DOMAIN\user' -RememberCredentials
#>
[CmdletBinding()]
param(
    [Alias('Path')][string]$SMBPath,
    [string]$Username,
    [switch]$RememberCredentials
)

if ($env:OS -ne 'Windows_NT') { throw 'This script requires Windows.' }
if ([Threading.Thread]::CurrentThread.GetApartmentState() -ne 'STA') {
    $exe = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
    # Preserve the parameters when relaunching in STA mode. No password is accepted
    # on the command line. Double trailing backslashes before a closing quote.
    function Quote-Argument([string]$value) {
        return '"' + [regex]::Replace([regex]::Replace($value,'(\\*)"','$1$1\"'),'(\\+)$','$1$1') + '"'
    }
    $arguments = '-NoProfile -STA -File ' + (Quote-Argument $PSCommandPath)
    if ($SMBPath) { $arguments += ' -SMBPath ' + (Quote-Argument $SMBPath) }
    if ($Username) { $arguments += ' -Username ' + (Quote-Argument $Username) }
    if ($RememberCredentials) { $arguments += ' -RememberCredentials' }
    Start-Process -FilePath $exe -ArgumentList $arguments -WindowStyle Hidden
    return
}

Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
Add-Type -AssemblyName Microsoft.VisualBasic
if (-not ('SmbBrowser.NativeMethods' -as [type])) {
    Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
namespace SmbBrowser {
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    public struct NETRESOURCE {
        public int dwScope, dwType, dwDisplayType, dwUsage;
        public string lpLocalName, lpRemoteName, lpComment, lpProvider;
    }
    public static class NativeMethods {
        [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
        public static extern int WNetAddConnection2(ref NETRESOURCE resource,
            string password, string userName, int flags);
        [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
        public static extern int WNetCancelConnection2(string name, int flags,
            [MarshalAs(UnmanagedType.Bool)] bool force);
        [DllImport("mpr.dll", CharSet = CharSet.Unicode)]
        public static extern int WNetGetConnection(string localName,
            System.Text.StringBuilder remoteName, ref int size);
    }
}
'@
}

[Windows.Forms.Application]::EnableVisualStyles()
$script:drive = $null
$script:share = $null
$script:current = $null
$script:busy = $false
$script:credentialRoot = $null
$script:credentialPath = $null
$script:storedCredential = $null
$script:credentialExists = $false
$script:updatingCredentials = $false
$script:rememberDefault = [bool]$RememberCredentials
$script:credentialDirectory = [IO.Path]::Combine([Environment]::GetFolderPath('LocalApplicationData'),'SMBShareBrowser','Credentials')

$form = New-Object Windows.Forms.Form
$form.Text = 'SMB Share Browser'
$form.StartPosition = 'CenterScreen'
$form.Size = [Drawing.Size]::new(1000, 710)
$form.MinimumSize = [Drawing.Size]::new(810, 590)
$form.Font = [Drawing.Font]::new('Segoe UI', 10)
$form.AutoScaleMode = 'Dpi'

function New-Label($caption, $x, $y, $width = 105) {
    $c = New-Object Windows.Forms.Label
    $c.Text = $caption; $c.Location = [Drawing.Point]::new($x,$y)
    $c.Size = [Drawing.Size]::new($width,24)
    $form.Controls.Add($c); return $c
}
function New-TextBox($x,$y,$width,$anchor = 'Top, Left, Right') {
    $c = New-Object Windows.Forms.TextBox
    $c.Location = [Drawing.Point]::new($x,$y); $c.Width = $width
    $c.Anchor = [Windows.Forms.AnchorStyles]$anchor
    $form.Controls.Add($c); return $c
}
function New-Button($caption,$x,$y,$width,$anchor = 'Top, Left') {
    $c = New-Object Windows.Forms.Button
    $c.Text = $caption; $c.Location = [Drawing.Point]::new($x,$y)
    $c.Size = [Drawing.Size]::new($width,32)
    $c.Anchor = [Windows.Forms.AnchorStyles]$anchor
    $form.Controls.Add($c); return $c
}
function Show-Error([string]$message) {
    [void][Windows.Forms.MessageBox]::Show($form,$message,'SMB Share Browser','OK','Error')
}
function Set-Status([string]$message) {
    $status.Text = $message; $status.Refresh()
}
function Set-Controls {
    $connected = [bool]$script:drive
    $connect.Enabled = -not ($connected -or $script:busy)
    $disconnect.Enabled = $connected -and -not $script:busy
    $shareBox.Enabled = $connect.Enabled; $userBox.Enabled = $connect.Enabled
    $passBox.Enabled = $connect.Enabled; $showPassword.Enabled = $connect.Enabled
    $rememberBox.Enabled = $connect.Enabled
    $forget.Enabled = $connect.Enabled -and $script:credentialExists
    $up.Enabled = $connected -and $script:current -and ($script:current.TrimEnd('\') -ne $script:drive) -and -not $script:busy
    $refresh.Enabled = $connected -and [bool]$script:current -and -not $script:busy
    $list.Enabled = $connected -and -not $script:busy
    $copy.Enabled = $connected -and ($list.SelectedItems.Count -gt 0) -and -not $script:busy
    $localBox.Enabled = -not $script:busy; $browse.Enabled = -not $script:busy
}
function Set-Busy([bool]$value) {
    $script:busy = $value; $form.UseWaitCursor = $value; Set-Controls
}
function Get-NetworkError([int]$code) {
    if ($code -eq 1219) {
        return 'Windows already has an SMB connection to this server using different credentials (1219). Close existing connections to this server, if safe, and try again. This tool will not disconnect your other sessions.'
    }
    return ('Windows error {0}: {1}' -f $code, ([ComponentModel.Win32Exception]::new($code).Message))
}

[void](New-Label 'SMB path' 18 22)
$shareBox = New-TextBox 128 19 836
$shareBox.Text = if ($SMBPath) { $SMBPath } else { '\\server\share' }
[void](New-Label 'Username' 18 60)
$userBox = New-TextBox 128 57 380 'Top, Left'
$userBox.Text = $Username
[void](New-Label 'Password' 18 98)
$passBox = New-TextBox 128 95 380 'Top, Left'
$passBox.UseSystemPasswordChar = $true
$showPassword = New-Object Windows.Forms.CheckBox
$showPassword.Text = 'Show password'; $showPassword.AutoSize = $true
$showPassword.Location = [Drawing.Point]::new(522,97); $form.Controls.Add($showPassword)
$showPassword.Add_CheckedChanged({ $passBox.UseSystemPasswordChar = -not $showPassword.Checked })
$connect = New-Button 'Connect' 734 54 110 'Top, Right'
$disconnect = New-Button 'Disconnect' 854 54 110 'Top, Right'
$rememberBox = New-Object Windows.Forms.CheckBox
$rememberBox.Text = 'Remember credentials'; $rememberBox.AutoSize = $true
$rememberBox.Location = [Drawing.Point]::new(128,128)
$rememberBox.Checked = $script:rememberDefault
$form.Controls.Add($rememberBox)
$credentialHint = New-Label 'DOMAIN\user or user@domain' 322 129 510
$credentialHint.Anchor = 'Top, Left, Right'; $credentialHint.AutoEllipsis = $true
$forget = New-Button 'Forget saved' 854 119 110 'Top, Right'

function Get-ShareRoot([string]$path) {
    if ($path.Trim().TrimEnd('\') -match '^\\\\([^\\/]+)\\([^\\/]+)(?:\\.*)?$') {
        return ('\\' + $Matches[1] + '\' + $Matches[2])
    }
    return $null
}
function Get-CredentialPath([string]$root) {
    $sha = [Security.Cryptography.SHA256]::Create()
    try {
        $digest = $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes($root.ToUpperInvariant()))
        $key = [BitConverter]::ToString($digest).Replace('-','').ToLowerInvariant()
        return [IO.Path]::Combine($script:credentialDirectory,($key + '.xml'))
    } finally { $sha.Dispose() }
}
function Update-CredentialHint {
    if ($script:storedCredential -and $script:storedCredential.UserName -ieq $userBox.Text.Trim()) {
        $credentialHint.Text = if ($rememberBox.Checked) { 'Saved password available. Leave password blank to reuse.' } else { 'Saved password available. Tick Remember credentials to reuse.' }
    } elseif ($script:storedCredential) {
        $credentialHint.Text = 'A credential is saved for another username on this share.'
    } elseif ($script:credentialExists) {
        $credentialHint.Text = 'Saved credential could not be read. Enter a new password or forget it.'
    } else { $credentialHint.Text = 'DOMAIN\user or user@domain' }
    Set-Controls
}
function Update-CredentialState {
    $root = Get-ShareRoot $shareBox.Text
    if ($root -ieq $script:credentialRoot) { Update-CredentialHint; return }
    $script:updatingCredentials = $true
    try {
        $script:credentialRoot = $root; $script:credentialPath = $null
        $script:storedCredential = $null; $script:credentialExists = $false
        if ($root) {
            $script:credentialPath = Get-CredentialPath $root
            $script:credentialExists = [IO.File]::Exists($script:credentialPath)
            if ($script:credentialExists) {
                try {
                    $saved = Import-Clixml -LiteralPath $script:credentialPath -ErrorAction Stop
                    if ($saved -is [Management.Automation.PSCredential]) { $script:storedCredential = $saved }
                } catch { $script:storedCredential = $null }
            }
        }
        if ($script:storedCredential -and -not $userBox.Text.Trim()) { $userBox.Text = $script:storedCredential.UserName }
        $rememberBox.Checked = $script:rememberDefault -or ($script:storedCredential -and $script:storedCredential.UserName -ieq $userBox.Text.Trim())
    } finally { $script:updatingCredentials = $false }
    Update-CredentialHint
}
function Save-ShareCredential([string]$root,[string]$user,[string]$password) {
    [void][IO.Directory]::CreateDirectory($script:credentialDirectory)
    $secure = if ($password.Length -gt 0) { ConvertTo-SecureString -String $password -AsPlainText -Force } else { [Security.SecureString]::new() }
    $credential = [Management.Automation.PSCredential]::new($user,$secure)
    $target = Get-CredentialPath $root
    $temporary = $target + '.' + [Guid]::NewGuid().ToString('N') + '.tmp'
    try {
        # Export-Clixml encrypts the SecureString using Windows DPAPI. Store only
        # after a successful connection; replace atomically to preserve old data on error.
        $credential | Export-Clixml -LiteralPath $temporary -ErrorAction Stop
        if ([IO.File]::Exists($target)) { [IO.File]::Replace($temporary,$target,[NullString]::Value) }
        else { [IO.File]::Move($temporary,$target) }
        $script:storedCredential = $credential; $script:credentialPath = $target; $script:credentialExists = $true
    } finally { if ([IO.File]::Exists($temporary)) { [IO.File]::Delete($temporary) } }
}

$up = New-Button 'Up' 18 164 70
$refresh = New-Button 'Refresh' 96 164 88
$pathBox = New-TextBox 194 167 770
$pathBox.ReadOnly = $true

$list = New-Object Windows.Forms.ListView
$list.Location = [Drawing.Point]::new(18,205)
$list.Size = [Drawing.Size]::new(946,365)
$list.Anchor = 'Top, Bottom, Left, Right'
$list.View = 'Details'; $list.FullRowSelect = $true; $list.GridLines = $false
$list.MultiSelect = $true; $list.HideSelection = $false
[void]$list.Columns.Add('Name',430)
[void]$list.Columns.Add('Type',135)
[void]$list.Columns.Add('Size',120,'Right')
[void]$list.Columns.Add('Modified',195)
$form.Controls.Add($list)

$localLabel = New-Label 'Copy to' 18 588
$localLabel.Anchor = 'Bottom, Left'
$localBox = New-TextBox 128 585 718 'Bottom, Left, Right'
$localBox.Text = [Environment]::GetFolderPath('MyDocuments')
$browse = New-Button 'Browse...' 854 582 110 'Bottom, Right'
$copy = New-Button 'Copy selected' 804 622 160 'Bottom, Right'
$status = New-Object Windows.Forms.Label
$status.Location = [Drawing.Point]::new(18,625)
$status.Size = [Drawing.Size]::new(775,40)
$status.Anchor = 'Bottom, Left, Right'; $status.AutoEllipsis = $true
$form.Controls.Add($status)

function Format-Size([long]$size) {
    if ($size -ge 1GB) { return ('{0:N2} GB' -f ($size / 1GB)) }
    if ($size -ge 1MB) { return ('{0:N1} MB' -f ($size / 1MB)) }
    if ($size -ge 1KB) { return ('{0:N1} KB' -f ($size / 1KB)) }
    return ('{0:N0} B' -f $size)
}
function Show-Folder([string]$path) {
    $path = [IO.Path]::GetFullPath($path)
    $root = $script:drive + '\'
    if (-not $path.StartsWith($root,[StringComparison]::OrdinalIgnoreCase)) { throw 'The requested path is outside the connected share.' }
    $directory = [IO.DirectoryInfo]::new($path)
    # Enumerate before replacing the old listing, so access-denied errors leave it intact.
    $entries = @($directory.GetFileSystemInfos() | Sort-Object @{Expression={-not (($_.Attributes -band [IO.FileAttributes]::Directory) -ne 0)}}, Name)
    $list.BeginUpdate()
    try {
        $list.Items.Clear()
        foreach ($entry in $entries) {
            $isDir = ($entry.Attributes -band [IO.FileAttributes]::Directory) -ne 0
            $item = New-Object Windows.Forms.ListViewItem($entry.Name)
            $kind = if ($isDir) { 'Folder' } elseif ($entry.Extension) { $entry.Extension.TrimStart('.').ToUpperInvariant() + ' file' } else { 'File' }
            [void]$item.SubItems.Add($kind)
            $length = if ($isDir) { '' } else { Format-Size $entry.Length }
            [void]$item.SubItems.Add($length)
            [void]$item.SubItems.Add($entry.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))
            $item.Tag = $entry
            [void]$list.Items.Add($item)
        }
    } finally { $list.EndUpdate() }
    $script:current = $path
    $relative = $path.Substring($root.Length).TrimEnd('\')
    $pathBox.Text = if ($relative) { $script:share + '\' + $relative } else { $script:share }
    Set-Status ('{0} items. Double-click a folder; Ctrl/Shift-click to select multiple items.' -f $entries.Count)
    Set-Controls
}
function Remove-Mapping {
    if (-not $script:drive) { return $true }
    # Remove only the drive created by this instance, and never force closed handles.
    $capacity = 2048; $buffer = [Text.StringBuilder]::new($capacity)
    $query = [SmbBrowser.NativeMethods]::WNetGetConnection($script:drive,$buffer,[ref]$capacity)
    if ($query -eq 0 -and -not $buffer.ToString().TrimEnd('\').Equals($script:share,[StringComparison]::OrdinalIgnoreCase)) {
        Show-Error ('Drive {0} no longer points to the original share. The replacement mapping will not be removed.' -f $script:drive)
        $script:drive = $null; $script:share = $null; $script:current = $null
        $list.Items.Clear(); $pathBox.Clear(); Set-Status 'Disconnected.'; Set-Controls
        return $true
    }
    $code = [SmbBrowser.NativeMethods]::WNetCancelConnection2($script:drive,0,$false)
    if ($code -ne 0 -and $code -ne 2250) {
        Show-Error ('Could not disconnect {0}. {1}' -f $script:drive,(Get-NetworkError $code))
        return $false
    }
    $script:drive = $null; $script:share = $null; $script:current = $null
    $list.Items.Clear(); $pathBox.Clear()
    Set-Status 'Disconnected.'; Set-Controls
    return $true
}

$connect.Add_Click({
    Update-CredentialState
    $unc = $shareBox.Text.Trim().TrimEnd('\')
    if ($unc -notmatch '^\\\\([^\\/]+)\\([^\\/]+)(?:\\(.*))?$') {
        Show-Error 'Enter a UNC path such as \\server\share or \\server\share\folder.'; return
    }
    $root = '\\' + $Matches[1] + '\' + $Matches[2]
    $subfolder = $Matches[3]
    $username = $userBox.Text.Trim()
    if (-not $username) { Show-Error 'Enter a username, such as DOMAIN\user or SERVER\user.'; return }
    Set-Busy $true; Set-Status ('Connecting to ' + $root + ' ...')
    $password = $passBox.Text
    try {
        if (-not $password -and $rememberBox.Checked -and $script:storedCredential -and $script:storedCredential.UserName -ieq $username) {
            $password = $script:storedCredential.GetNetworkCredential().Password
        }
        $occupied = @([IO.DriveInfo]::GetDrives() | ForEach-Object { $_.Name.TrimEnd('\') })
        $lastCode = 85
        foreach ($letter in 90..68) {
            $candidate = ([char]$letter).ToString() + ':'
            if ($occupied -contains $candidate) { continue }
            # Also avoid unavailable but remembered network mappings.
            $capacity = 2048; $buffer = [Text.StringBuilder]::new($capacity)
            $query = [SmbBrowser.NativeMethods]::WNetGetConnection($candidate,$buffer,[ref]$capacity)
            if ($query -in 0,1201,234) { continue }
            $resource = New-Object SmbBrowser.NETRESOURCE
            $resource.dwType = 1; $resource.lpLocalName = $candidate; $resource.lpRemoteName = $root
            $lastCode = [SmbBrowser.NativeMethods]::WNetAddConnection2([ref]$resource,$password,$username,4)
            if ($lastCode -eq 0) { $script:drive = $candidate; $script:share = $root; break }
            if ($lastCode -notin 85,1202) { throw (Get-NetworkError $lastCode) }
        }
        if (-not $script:drive) { throw 'No available drive letter could be used for the temporary connection.' }
        $start = $script:drive + '\'
        if ($subfolder) {
            try { Show-Folder ([IO.Path]::Combine($start,$subfolder)) }
            catch {
                $initialError = $_.Exception.Message
                Show-Folder $start
                Show-Error ('Connected, but the requested subfolder could not be opened. Showing the share root instead.' + "`r`n`r`n" + $initialError)
            }
        } else { Show-Folder $start }
        if ($rememberBox.Checked) {
            try { Save-ShareCredential $root $username $password; Update-CredentialHint }
            catch { Show-Error ('Connected successfully, but could not save the credential: ' + $_.Exception.Message) }
        }
    } catch {
        $message = $_.Exception.Message
        if ($script:drive) { [void](Remove-Mapping) }
        Show-Error $message; Set-Status 'Connection or listing failed.'
    } finally {
        $passBox.Clear(); $password = $null; $showPassword.Checked = $false
        Set-Busy $false
    }
})
$shareBox.Add_TextChanged({
    if ((Get-ShareRoot $shareBox.Text) -ine $script:credentialRoot) {
        $passBox.Clear()
        $forget.Enabled = $false
        $credentialHint.Text = 'Leave the path field to check for saved credentials.'
    }
})
$shareBox.Add_Leave({ Update-CredentialState })
$userBox.Add_TextChanged({
    if (-not $script:updatingCredentials) { $passBox.Clear(); Update-CredentialHint }
})
$rememberBox.Add_CheckedChanged({ if (-not $script:updatingCredentials) { Update-CredentialHint } })
$forget.Add_Click({
    Update-CredentialState
    if (-not $script:credentialExists) { return }
    $answer = [Windows.Forms.MessageBox]::Show($form,('Forget the credential saved for ' + $script:credentialRoot + '?'),'Forget saved credential','YesNo','Question')
    if ($answer -ne 'Yes') { return }
    try {
        [IO.File]::Delete($script:credentialPath)
        $script:storedCredential = $null; $script:credentialExists = $false
        $rememberBox.Checked = $false; $passBox.Clear(); Update-CredentialHint
        Set-Status 'Saved credential removed.'
    } catch { Show-Error ('Could not remove the saved credential: ' + $_.Exception.Message) }
})
$disconnect.Add_Click({ if (-not $script:busy) { [void](Remove-Mapping) } })
$up.Add_Click({
    if ($script:busy -or -not $script:current) { return }
    try {
        Set-Busy $true
        $parent = [IO.Directory]::GetParent($script:current)
        if ($parent) { Show-Folder $parent.FullName }
    } catch { Show-Error $_.Exception.Message } finally { Set-Busy $false }
})
$refresh.Add_Click({
    try { Set-Busy $true; Show-Folder $script:current }
    catch { Show-Error $_.Exception.Message } finally { Set-Busy $false }
})
$list.Add_SelectedIndexChanged({ Set-Controls })
$list.Add_KeyDown({
    param($sender,$eventArgs)
    if ($eventArgs.Control -and $eventArgs.KeyCode -eq 'A') {
        $list.BeginUpdate()
        try { foreach ($item in $list.Items) { $item.Selected = $true } }
        finally { $list.EndUpdate() }
        $eventArgs.SuppressKeyPress = $true
    }
})
$list.Add_DoubleClick({
    if ($script:busy -or $list.SelectedItems.Count -ne 1) { return }
    $entry = $list.SelectedItems[0].Tag
    if (($entry.Attributes -band [IO.FileAttributes]::Directory) -eq 0) { return }
    try { Set-Busy $true; Show-Folder $entry.FullName }
    catch { Show-Error $_.Exception.Message } finally { Set-Busy $false }
})
$browse.Add_Click({
    $dialog = New-Object Windows.Forms.FolderBrowserDialog
    try {
        $dialog.Description = 'Choose a local destination folder'; $dialog.ShowNewFolderButton = $true
        if ([IO.Directory]::Exists($localBox.Text)) { $dialog.SelectedPath = $localBox.Text }
        if ($dialog.ShowDialog($form) -eq 'OK') { $localBox.Text = $dialog.SelectedPath }
    } finally { $dialog.Dispose() }
})
$copy.Add_Click({
    if ($script:busy -or $list.SelectedItems.Count -eq 0) { return }
    try {
        $destination = $localBox.Text.Trim()
        if ($destination -notmatch '^[A-Za-z]:\\') { throw 'Choose a local drive folder, not a UNC network path.' }
        $destination = [IO.Path]::GetFullPath($destination)
        $targetDrive = [IO.DriveInfo]::new([IO.Path]::GetPathRoot($destination))
        if ($targetDrive.DriveType -notin [IO.DriveType]::Fixed,[IO.DriveType]::Removable,[IO.DriveType]::Ram) { throw 'Choose a local fixed or removable drive, not a network drive.' }
        if (-not [IO.Directory]::Exists($destination)) { throw 'The destination folder does not exist. Use Browse to choose or create it.' }
        $selection = @($list.SelectedItems | ForEach-Object { $_.Tag })
        $reply = [Windows.Forms.MessageBox]::Show($form,('Copy {0} selected item(s), including folder contents, to:{1}{1}{2}' -f $selection.Count,"`r`n",$destination),'Confirm copy','OKCancel','Question')
        if ($reply -ne 'OK') { return }
    } catch { Show-Error $_.Exception.Message; return }

    $completed = 0; $failed = 0; $cancelled = $false
    Set-Busy $true
    try {
        foreach ($entry in $selection) {
            Set-Status ('Copying: ' + $entry.Name)
            $target = [IO.Path]::Combine($destination,$entry.Name)
            try {
                # Windows supplies progress, collision and cancellation dialogs.
                if (($entry.Attributes -band [IO.FileAttributes]::Directory) -ne 0) {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::CopyDirectory($entry.FullName,$target,[Microsoft.VisualBasic.FileIO.UIOption]::AllDialogs,[Microsoft.VisualBasic.FileIO.UICancelOption]::ThrowException)
                } else {
                    [Microsoft.VisualBasic.FileIO.FileSystem]::CopyFile($entry.FullName,$target,[Microsoft.VisualBasic.FileIO.UIOption]::AllDialogs,[Microsoft.VisualBasic.FileIO.UICancelOption]::ThrowException)
                }
                $completed++
            } catch {
                $errorObject = $_.Exception
                while ($errorObject.InnerException) { $errorObject = $errorObject.InnerException }
                if ($errorObject -is [OperationCanceledException]) { $cancelled = $true; break }
                $failed++
                $decision = [Windows.Forms.MessageBox]::Show($form,('Could not copy {0}:{1}{2}{1}{1}Continue with remaining selected items?' -f $entry.Name,"`r`n",$errorObject.Message),'Copy error','YesNo','Warning')
                if ($decision -ne 'Yes') { $cancelled = $true; break }
            }
        }
    } finally {
        Set-Busy $false
        $summary = '{0} item(s) processed without a reported error; {1} failed.' -f $completed,$failed
        if ($cancelled) { $summary += ' Copy stopped; some files may already have been copied.' }
        Set-Status $summary
        $icon = if ($cancelled -or $failed) { 'Warning' } else { 'Information' }
        [void][Windows.Forms.MessageBox]::Show($form,$summary,'Copy result','OK',$icon)
    }
})
$form.Add_FormClosing({
    param($sender,$eventArgs)
    if ($script:busy) { $eventArgs.Cancel = $true; return }
    if (-not (Remove-Mapping)) {
        $answer = [Windows.Forms.MessageBox]::Show($form,'The temporary mapping could not be removed. Close anyway and leave it connected?','Disconnect failed','YesNo','Warning')
        if ($answer -ne 'Yes') { $eventArgs.Cancel = $true }
    }
})
$form.AcceptButton = $connect
Update-CredentialState
Set-Status 'Enter the share path and credentials, then select Connect.'
Set-Controls
try { [void]$form.ShowDialog() } finally { $passBox.Clear(); $form.Dispose() }
