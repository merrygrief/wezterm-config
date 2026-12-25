param(
    [int]$PaneProcessId = 0,
    [string]$HostTarget = "",
    [string]$RemoteDir = "",
    [string]$CompletionToken = ""
)

$ErrorActionPreference = "Stop"
$RemotePort = 22
$UploadSucceeded = $false

function Write-Step {
    param([string]$Message)

    Write-Host ("[{0}] {1}" -f (Get-Date -Format "HH:mm:ss"), $Message)
}

Add-Type -AssemblyName System.Windows.Forms

# Reject unsupported clipboard content before doing any SSH work.
$files = @()
$folders = @()

if ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
    $dropList = [System.Windows.Forms.Clipboard]::GetFileDropList()

    foreach ($item in $dropList) {
        if (Test-Path -LiteralPath $item -PathType Leaf) {
            $files += [string]$item
        }
        elseif (Test-Path -LiteralPath $item -PathType Container) {
            $folders += [string]$item
        }
    }
}

try {
    if ($folders.Count -gt 0) {
        throw "Folder upload is not supported. Copy files only."
    }

    if ($files.Count -eq 0) {
        throw "No copied files found in the clipboard. Copy one or more files in Explorer, then retry."
    }

    $Host.UI.RawUI.WindowTitle = 'upload'

    Write-Host ""
    Write-Host "========== WezTerm SCP Upload =========="

    $scp = (Get-Command scp.exe -ErrorAction Stop).Source
    $ssh = (Get-Command ssh.exe -ErrorAction Stop).Source

    # Identify the SSH process associated with the original pane.
    if ([string]::IsNullOrWhiteSpace($HostTarget)) {
        if ($PaneProcessId -le 0) {
            throw "Missing PaneProcessId; cannot identify the SSH session."
        }

        Write-Step "Detecting SSH session for pane PID $PaneProcessId ..."

        $all = @(Get-CimInstance Win32_Process)
        $byPid = @{}
        $children = @{}

        foreach ($process in $all) {
            $processId = [int]$process.ProcessId
            $byPid[$processId] = $process

            $parentId = [int]$process.ParentProcessId

            if (-not $children.ContainsKey($parentId)) {
                $children[$parentId] = @()
            }

            $children[$parentId] += $process
        }

        $related = @{}
        $currentId = $PaneProcessId

        # Include the pane process and its ancestors.
        while ($currentId -gt 0 -and $byPid.ContainsKey($currentId)) {
            $process = $byPid[$currentId]
            $related[[int]$process.ProcessId] = $process
            $currentId = [int]$process.ParentProcessId
        }

        # Include descendants of the pane process.
        $queue = [System.Collections.Queue]::new()
        $queue.Enqueue($PaneProcessId)

        while ($queue.Count -gt 0) {
            $parentId = [int]$queue.Dequeue()

            if ($children.ContainsKey($parentId)) {
                foreach ($child in $children[$parentId]) {
                    $childId = [int]$child.ProcessId

                    if (-not $related.ContainsKey($childId)) {
                        $related[$childId] = $child
                        $queue.Enqueue($childId)
                    }
                }
            }
        }

        $sshCandidates = @(
            $related.Values |
                Where-Object { $_.Name -ieq 'ssh.exe' }
        )

        if ($sshCandidates.Count -ne 1) {
            $details = ($sshCandidates | ForEach-Object {
                "PID=$($_.ProcessId); CommandLine=$($_.CommandLine)"
            }) -join "`n"

            throw @"
Cannot uniquely identify the SSH process for pane PID $PaneProcessId.
Number of SSH processes found: $($sshCandidates.Count)
$details
Check the pane PID and the SSH process tree.
"@
        }

        $sshProcess = $sshCandidates[0]
        $commandLine = [string]$sshProcess.CommandLine

        # Parse the usual user@host destination.
        $targetMatch = [regex]::Match(
            $commandLine,
            '(?:"(?<target>[^"]+@[^"]+)"|(?<!\S)(?<target>[^\s"]+@[^\s"]+))'
        )

        if ($targetMatch.Success) {
            $HostTarget = $targetMatch.Groups['target'].Value
        } else {
            # Existing WezTerm sessions may use ssh.exe [-p port] -l user host.
            $loginMatch = [regex]::Match(
                $commandLine,
                '(?:^|\s)-l\s+"?(?<login>[\w.-]+)"?\s+(?:-p\s+"?\d+"?\s+)?"?(?<server>[\w][\w.-]*)"?\s*$'
            )
            if (-not $loginMatch.Success) {
                throw 'Cannot identify SSH destination. Expected user@host or -l user host.'
            }
            $HostTarget = $loginMatch.Groups['login'].Value + '@' + $loginMatch.Groups['server'].Value
        }

        # Parse the SSH port if -p was specified.
        $portMatch = [regex]::Match(
            $commandLine,
            '(?i)(?:^|\s)-p\s+"?(?<port>\d+)'
        )

        if ($portMatch.Success) {
            $RemotePort = [int]$portMatch.Groups['port'].Value
        }

        Write-Step "Detected SSH PID: $($sshProcess.ProcessId)"

        if ([string]::IsNullOrWhiteSpace($RemoteDir)) {
            # Avoid loading the NetTCPIP CIM module on the common path.
            $timer = [Diagnostics.Stopwatch]::StartNew()
            $pattern = '^\s*TCP\s+\S+:(\d+)\s+\S+:' + $RemotePort + '\s+ESTABLISHED\s+' + $sshProcess.ProcessId + '\s*$'
            $ports = @()
            try {
                $ports = @(foreach ($line in (& "$env:SystemRoot\System32\netstat.exe" -ano)) {
                    if ($line -match $pattern) { [int]$Matches[1] }
                })
            } catch { $ports = @() }
            if ($ports.Count -eq 0) {
                Write-Step 'Retrying local port lookup with Get-NetTCPConnection ...'
                $ports = @(Get-NetTCPConnection -OwningProcess $sshProcess.ProcessId `
                    -State Established -RemotePort $RemotePort -ErrorAction SilentlyContinue |
                    Select-Object -ExpandProperty LocalPort)
            }
            if ($ports.Count -ne 1) {
                throw "Cannot uniquely identify the SSH connection for PID $($sshProcess.ProcessId)."
            }
            $sshLocalPort = $ports[0]
            Write-Step "Local port lookup: $($timer.ElapsedMilliseconds) ms"
        }
    }

    if ([string]::IsNullOrWhiteSpace($RemoteDir)) {
        Write-Step "Locating the pane's remote working directory ..."

        # Match the remote shell process via SSH_CONNECTION (client ip + pane's
        # client port), then read its /proc/<pid>/cwd.
        # No double quotes allowed: PowerShell 5.1 passes embedded " to native
        # commands unescaped, fragmenting the argument. Field comparison uses
        # positional parameters instead of case patterns (unquoted spaces end
        # a pattern token, and the ip follows '=' so *" $ip $port "* never
        # matches the real SSH_CONNECTION value).
        $remoteCwdQuery = @'
export LC_ALL=C
set -- $SSH_CLIENT
cip=$1
for p in /proc/[0-9]*; do
    e=$(tr '\0' '\n' < $p/environ 2>/dev/null | grep '^SSH_CONNECTION=') || continue
    set -- $e
    [ x$1 = xSSH_CONNECTION=$cip ] || continue
    case $2 in
        {PORT})
            ;;
        *)
            continue
            ;;
    esac
    exe=$(basename $(readlink $p/exe 2>/dev/null))
    case $exe in
        bash|sh|zsh|fish|ksh)
            readlink $p/cwd
            break
            ;;
    esac
done
'@

        # The here-string inherits the script file's line endings; the remote
        # shell only accepts LF.
        $remoteCwdQuery = $remoteCwdQuery.Replace("`r`n", "`n")
        $remoteCwdQuery = $remoteCwdQuery.Replace('{PORT}', [string]$sshLocalPort)

        $remoteDirQuery = & $ssh -p $RemotePort $HostTarget $remoteCwdQuery | Out-String
        $remoteDirQueryExit = $LASTEXITCODE

        if ($remoteDirQueryExit -ne 0) {
            throw "The remote working directory query failed. Check the SSH connection and remote shell."
        }

        $RemoteDir = ($remoteDirQuery -split "`r?`n")[0].Trim()

        if ([string]::IsNullOrWhiteSpace($RemoteDir)) {
            throw "Cannot locate the pane's remote shell on the server; the working directory could not be determined."
        }
    }

    $RemoteDir = $RemoteDir.Trim()

    # Accept only absolute Linux paths.
    if ($RemoteDir -notmatch '^/' -or
        $RemoteDir -match '^/[A-Za-z]:/' -or
        $RemoteDir -match '^//[A-Za-z]:/' -or
        $RemoteDir -match '^file://' -or
        $RemoteDir -match '[\r\n]') {
        throw "Invalid remote directory: '$RemoteDir'. Expected a Linux absolute path such as /usr/local/workspace/jars."
    }

    if ($RemoteDir.Length -gt 1) {
        $RemoteDir = $RemoteDir.TrimEnd('/')
    }

    Write-Step "Found $($files.Count) file(s) to upload."
    Write-Step "Remote host: $HostTarget"
    Write-Step "Remote port: $RemotePort"
    Write-Step "Upload destination directory: $RemoteDir"

    $uploadedPaths = @()

    foreach ($file in $files) {
        $name = [IO.Path]::GetFileName($file)

        if ([string]::IsNullOrWhiteSpace($name)) {
            throw "Cannot determine the file name: $file"
        }

        if ($RemoteDir -eq '/') {
            $remotePath = "/$name"
        }
        else {
            $remotePath = "$RemoteDir/$name"
        }

        $uploadedPaths += $remotePath
    }

    # Require an existing directory even for a single source file.
    $destination = $RemoteDir.TrimEnd('/') + '/'
    Write-Step "Uploading $($files.Count) file(s) in one SCP session ..."
    & $scp -P $RemotePort -- @files "${HostTarget}:$destination"
    if ($LASTEXITCODE -ne 0) {
        throw "SCP upload failed. Check the errors above and verify that $destination exists and is writable."
    }

    Write-Host ""
    Write-Host "========== Upload Successful =========="
    Write-Host "Uploaded $($uploadedPaths.Count) file(s)."
    Write-Host "Uploaded remote paths:"

    foreach ($path in $uploadedPaths) {
        Write-Host "  ${HostTarget}:$path"
    }

    $UploadSucceeded = $true
}
catch {
    Write-Host ""
    Write-Host "========== UPLOAD FAILED ==========" -ForegroundColor Red
    Write-Host $_.Exception.Message -ForegroundColor Red
}
finally {
    $status = if ($UploadSucceeded) { "SUCCESS" } else { "FAILED" }

    if (-not [string]::IsNullOrWhiteSpace($CompletionToken)) {
        Write-Host ("__WEZTERM_UPLOAD_DONE__{0}:{1}" -f $CompletionToken, $status)
    }

    Start-Sleep -Milliseconds 750
}
