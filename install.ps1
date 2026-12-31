& {
    $ErrorActionPreference = 'Stop'
    $ProgressPreference = 'SilentlyContinue'

    if ([Environment]::OSVersion.Platform -ne 'Win32NT' -or -not [Environment]::Is64BitOperatingSystem) {
        throw 'Orbit requires 64-bit Windows.'
    }
    $local = [Environment]::GetFolderPath('LocalApplicationData')
    if (-not $local) { throw 'The current user has no LocalAppData directory.' }
    $folder = [IO.Path]::Combine($local, 'Programs', 'Orbit')
    $exe = [IO.Path]::Combine($folder, 'Orbit.exe')

    function Get-OrbitVersion {
        if (-not [IO.File]::Exists($exe)) { return }
        $info = [Diagnostics.FileVersionInfo]::GetVersionInfo($exe)
        if (-not $info.FileVersion) { throw "Cannot verify the version of $exe." }
        return [version]::new($info.FileMajorPart, $info.FileMinorPart, $info.FileBuildPart)
    }

    function Assert-OrbitClosed {
        foreach ($app in (Get-Process -Name Orbit -ErrorAction SilentlyContinue)) {
            if (-not $app.Path -or $app.Path -ieq $exe) {
                throw 'Orbit is running. Close the window and exit the UI from the system tray before retrying. On older versions, finish your work first.'
            }
        }
    }

    $tls = [Net.ServicePointManager]::SecurityProtocol
    $temp = $null
    try {
        if ($PSVersionTable.PSVersion.Major -eq 5) {
            [Net.ServicePointManager]::SecurityProtocol = $tls -bor [Net.SecurityProtocolType]::Tls12
        }
        Write-Host 'Checking the latest Orbit release...'
        $api = 'https://api.github.com/repos/thingun/orbit-releases/releases/latest'
        $release = Invoke-RestMethod -Uri $api -UseBasicParsing -MaximumRedirection 0 -TimeoutSec 45 -UserAgent 'Orbit-Installer' -Headers @{ Accept = 'application/vnd.github+json' }
        $tag = $release.tag_name
        if ($release.draft -isnot [bool] -or $release.draft -or $release.prerelease -isnot [bool] -or $release.prerelease -or
            $tag -isnot [string] -or $tag -cnotmatch '\Av[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,5}\z') {
            throw 'Expected an official Orbit release tagged vX.Y.Z.'
        }
        $latest = [version]$tag.Substring(1)
        if ("v$latest" -cne $tag -or $latest.Major -gt 255 -or $latest.Minor -gt 255 -or $latest.Build -gt 65535) {
            throw 'Invalid Orbit release version.'
        }

        $assets = @($release.assets | Where-Object { $_.name -ieq 'OrbitSetup.msi' })
        if ($assets.Count -ne 1) { throw 'Expected exactly one OrbitSetup.msi in the release.' }
        $asset = $assets[0]
        $url = "https://github.com/thingun/orbit-releases/releases/download/$tag/OrbitSetup.msi"
        if ($asset.name -cne 'OrbitSetup.msi' -or $asset.state -cne 'uploaded' -or
            -not [string]::Equals($asset.browser_download_url, $url, [StringComparison]::Ordinal) -or
            ($asset.size -isnot [int] -and $asset.size -isnot [long]) -or $asset.size -le 0 -or $asset.size -gt 512MB -or
            $asset.digest -isnot [string] -or $asset.digest -cnotmatch '\Asha256:[0-9a-fA-F]{64}\z') {
            throw 'Invalid Orbit installer URL, upload status, size or SHA-256 digest.'
        }

        $installed = Get-OrbitVersion
        if ($installed -gt $latest) {
            Write-Host "Keeping newer Orbit $installed. No downgrade performed."
        } elseif ($installed -eq $latest) {
            Write-Host "Orbit $installed is already installed."
        } else {
            Assert-OrbitClosed
            $name = 'Orbit-' + [guid]::NewGuid().ToString('N')
            $temp = New-Item -ItemType Directory -Path ([IO.Path]::Combine([IO.Path]::GetTempPath(), $name))
            $msi = [IO.Path]::Combine($temp.FullName, 'OrbitSetup.msi')
            Write-Host "Downloading Orbit $latest..."
            Invoke-WebRequest -Uri $url -UseBasicParsing -UserAgent 'Orbit-Installer' -TimeoutSec 600 -OutFile $msi

            # Keep the verified file read-only until Windows Installer has finished.
            $locked = [IO.File]::OpenRead($msi)
            try {
                if ($locked.Length -ne $asset.size) { throw 'Installer size mismatch. Installation stopped.' }
                $hash = Get-FileHash -InputStream $locked -Algorithm SHA256
                if ("sha256:$($hash.Hash)" -ine $asset.digest) { throw 'Installer SHA-256 mismatch. Installation stopped.' }
                Assert-OrbitClosed
                if ((Get-OrbitVersion) -ne $installed) { throw 'Orbit changed during download. Run this command again.' }
                Write-Host "Installing Orbit $latest for the current user..."
                $system = [Environment]::SystemDirectory
                $arguments = '/i "' + $msi + '" /qn /norestart MSIRESTARTMANAGERCONTROL=DisableShutdown'
                $process = Start-Process -FilePath ([IO.Path]::Combine($system, 'msiexec.exe')) -ArgumentList $arguments -WorkingDirectory $system -WindowStyle Hidden -Wait -PassThru
                $code = $process.ExitCode
                $process.Dispose()
                if ($code -notin 0, 3010) { throw "Windows Installer failed with exit code $code." }
            } finally {
                $locked.Dispose()
            }
            $installed = Get-OrbitVersion
            if ($code -eq 3010) {
                Write-Warning 'Windows needs a restart to finish installing Orbit. Restart before using Orbit.'
                if ($installed -ne $latest) { return }
            }
            if ($installed -ne $latest) { throw "Could not verify Orbit $latest at $exe." }
        }
    } finally {
        if ($PSVersionTable.PSVersion.Major -eq 5) { [Net.ServicePointManager]::SecurityProtocol = $tls }
        if ($null -ne $temp) {
            try {
                [IO.File]::Delete($msi)
                [IO.Directory]::Delete($temp.FullName)
            } catch {
                Write-Warning "Could not remove the temporary installer in $($temp.FullName)."
            }
        }
    }

    if (($env:Path -split ';', 2)[0].TrimEnd('\') -ine $folder) {
        $env:Path = "$folder;$env:Path"
    }
    $command = Get-Command -Name orbit -ErrorAction SilentlyContinue
    if (-not $command -or $command.CommandType -ne 'Application' -or $command.Path -ine $exe) {
        Write-Warning "The command 'orbit' does not resolve to the installed Orbit. To run it, use & '$($exe.Replace("'", "''"))'"
        return
    }
    Write-Host "Orbit $installed is installed at $exe"
    Write-Host 'To start Orbit, type: orbit'
}
