& (Join-Path (Split-Path -Parent $MyInvocation.MyCommand.Path) "harness-exec.ps1") "harness-android" @args
exit $LASTEXITCODE
