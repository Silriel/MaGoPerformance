[CmdletBinding()]
param()

$ErrorActionPreference = 'Stop'
$worker = Join-Path (Split-Path -Parent $PSScriptRoot) 'Scripts\MaGoPerformance.ps1'
$tokens = $null
$parseErrors = $null
[void][Management.Automation.Language.Parser]::ParseFile(
    $worker,
    [ref]$tokens,
    [ref]$parseErrors
)
if ($parseErrors.Count -ne 0) {
    throw "O worker possui $($parseErrors.Count) erro(s) de parser."
}

$operationId = 'test-plan-' + [guid]::NewGuid().ToString('N')
$resultPath = Join-Path $env:ProgramData "MaGoPerformance\Operations\$operationId.json"
$sid = [Security.Principal.WindowsIdentity]::GetCurrent().User.Value
$output = & powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File $worker `
    -Operation Plan `
    -OperationId $operationId `
    -UserSid $sid `
    -Categories Recommended,Maximum,VisualGaming,Experimental,Maintenance

if ($LASTEXITCODE -ne 0) {
    throw "Plan terminou com codigo $LASTEXITCODE`: $output"
}
$result = $output | ConvertFrom-Json
if (-not [bool]$result.Success) { throw "Plan informou falha: $($result.Message)" }
if ([int]$result.ItemCount -lt 70) { throw "Plan retornou somente $($result.ItemCount) itens." }
if (Test-Path -LiteralPath $resultPath) { throw 'Plan criou um resultado persistente e deixou de ser somente leitura.' }

[pscustomobject]@{
    ParserErrors = $parseErrors.Count
    Success = [bool]$result.Success
    ItemCount = [int]$result.ItemCount
    MutatedProgramData = $false
}
