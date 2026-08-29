# Runs the hub from source, with templates re-read on every request.

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
Set-Location $root

$luvi = if ($IsLinux) { 'deps/luvi/luvi-Linux-x86_64-luajit-regular' } else { 'deps\luvi\luvi-Windows-amd64-luajit-regular.exe' }
& (Join-Path $root $luvi) .
