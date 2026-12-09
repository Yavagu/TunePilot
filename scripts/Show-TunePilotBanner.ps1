function Show-TunePilotBanner {
    $Host.UI.RawUI.WindowTitle = 'TunePilot Helper'
    $Host.UI.RawUI.BackgroundColor = 'Black'
    $Host.UI.RawUI.ForegroundColor = 'Green'
    Clear-Host
    $banner = @'
  _____                 ____  _ _       _
 |_   _|   _ _ __   ___|  _ \(_) | ___ | |_
   | || | | | '_ \ / _ \ |_) | | |/ _ \| __|
   | || |_| | | | |  __/  __/| | | (_) | |_
   |_| \__,_|_| |_|\___|_|   |_|_|\___/ \__|
                 H E L P E R
'@
    foreach ($line in ($banner -split '\r?\n')) {
        Write-Host $line -ForegroundColor Green
        Start-Sleep -Milliseconds 65
    }
    Write-Host ''
}
