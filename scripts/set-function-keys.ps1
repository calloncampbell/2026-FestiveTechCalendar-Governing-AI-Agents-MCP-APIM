<#
.SYNOPSIS
  azd postdeploy: copy the Function App keys into APIM secret named values.
  Keys are read at deploy time and never written to the repo or azd env.
#>
$ErrorActionPreference = 'Stop'
$rg = $env:AZURE_RESOURCE_GROUP
$func = $env:FUNCTION_APP_NAME
$apim = $env:APIM_NAME
if (-not ($rg -and $func -and $apim)) { throw 'Run via azd (needs AZURE_RESOURCE_GROUP, FUNCTION_APP_NAME, APIM_NAME).' }

$sub = if ($env:AZURE_SUBSCRIPTION_ID) { $env:AZURE_SUBSCRIPTION_ID } else { az account show --query id -o tsv }

# Target the azd subscription explicitly: the az CLI default subscription can differ from azd's.
$siteUrl = "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.Web/sites/$func"

# Host keys are served by the Functions host, which can take a few minutes to come up after deploy.
function Get-HostKeys {
    for ($i = 1; $i -le 20; $i++) {
        $json = az rest --method post --url "$siteUrl/host/default/listkeys?api-version=2022-03-01" 2>$null
        if ($LASTEXITCODE -eq 0 -and $json) {
            $k = $json | ConvertFrom-Json
            if ($k.systemKeys.mcp_extension) { return $k }
            if ($i -eq 1 -and -not $k.functionKeys.default) { New-DefaultKey }
        }
        Write-Host "Waiting for the Functions host keys (attempt $i/20)..."
        Start-Sleep -Seconds 15
    }
    throw 'Function host keys (including mcp_extension) were not available after 5 minutes.'
}

# Flex Consumption apps have no 'default' host function key until one is created.
function New-DefaultKey {
    $value = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(32)).Replace('+', '-').Replace('/', '_').TrimEnd('=')
    $body = @{ properties = @{ name = 'default'; value = $value } } | ConvertTo-Json -Compress
    $tmp = New-TemporaryFile
    Set-Content -Path $tmp -Value $body -Encoding utf8
    az rest --method put --url "$siteUrl/host/default/functionKeys/default?api-version=2022-03-01" --body "@$tmp" --output none
    $ok = $LASTEXITCODE -eq 0
    Remove-Item $tmp
    if (-not $ok) { Write-Warning "Creating the 'default' function key failed (see error above)." }
}

$keys = Get-HostKeys
$hostKey = $keys.functionKeys.default
if (-not $hostKey) {
    New-DefaultKey
    $keys = Get-HostKeys
    $hostKey = $keys.functionKeys.default
}
if (-not $hostKey) { throw "Function host key 'default' not found and could not be created." }
$mcpKey = $keys.systemKeys.mcp_extension

$base = "https://management.azure.com/subscriptions/$sub/resourceGroups/$rg/providers/Microsoft.ApiManagement/service/$apim/namedValues"
function Set-NamedValue($name, $value) {
    $body = @{ properties = @{ displayName = $name; secret = $true; value = $value } } | ConvertTo-Json -Compress
    $tmp = New-TemporaryFile
    Set-Content -Path $tmp -Value $body -Encoding utf8
    az rest --method put --url "$base/$name`?api-version=2024-05-01" --body "@$tmp" --output none
    Remove-Item $tmp
    Write-Host "Updated APIM named value '$name'"
}
Set-NamedValue 'functionKey' $hostKey
Set-NamedValue 'mcpExtensionKey' $mcpKey
