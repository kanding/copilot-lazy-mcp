param(
    [string]$ConfigPath = (Join-Path $PSScriptRoot 'servers.json'),
    [ValidateRange(1, 86400)][int]$IdleSeconds = 300,
    [ValidateRange(1, 3600)][int]$TimeoutSeconds = 60
)

$ErrorActionPreference = 'Stop'
$utf8 = [Text.UTF8Encoding]::new($false)
[Console]::InputEncoding = $utf8
[Console]::OutputEncoding = $utf8
$versions = @('2025-11-25', '2025-06-18', '2025-03-26', '2024-11-05')
$identity = @{ name = 'lazy-mcp'; version = '1.2.0' }
$servers = @{}
$sessions = @{}
$sequence = 0

function Read-Json([string]$Line) {
    if ($PSVersionTable.PSVersion -ge [version]'7.5') {
        return ConvertFrom-Json -InputObject $Line -DateKind String
    }
    return ConvertFrom-Json -InputObject $Line
}

function Json($Value) {
    ConvertTo-Json -InputObject $Value -Depth 100 -Compress -WarningAction Stop
}

function Text-Result([string]$Text, [bool]$Failed = $false) {
    @{ content = @(@{ type = 'text'; text = $Text }); isError = $Failed }
}

function Check-Server($Name, $Cfg) {
    if (($Cfg.type -and $Cfg.type -notin @('stdio', 'local')) -or [string]::IsNullOrWhiteSpace($Cfg.command)) {
        throw "Server '$Name' needs a stdio command."
    }
    if (($null -ne $Cfg.args -and $Cfg.args -isnot [array]) -or
        ($null -ne $Cfg.env -and $Cfg.env -isnot [pscustomobject])) {
        throw "Server '$Name' expects args as an array and env as an object."
    }
    if ($Cfg.PSObject.Properties['tools'] -and
        ($Cfg.tools -isnot [array] -or $Cfg.tools.Count -ne 1 -or $Cfg.tools[0] -ne '*')) {
        throw "Server '$Name' has a tool filter. This proxy only supports unrestricted tool lists."
    }
}

$config = Read-Json ([IO.File]::ReadAllText((Resolve-Path -LiteralPath $ConfigPath).Path, $utf8))
if ($config.servers -isnot [pscustomobject]) { throw 'Expected a JSON object with a servers object.' }
$catalog = @(foreach ($entry in $config.servers.PSObject.Properties) {
    $cfg = $entry.Value
    Check-Server $entry.Name $cfg
    $servers[$entry.Name] = $cfg
    @{ name = $entry.Name; description = [string]$cfg.description }
})
$summary = ($catalog | ForEach-Object { "- $($_.name): $($_.description)" }) -join "`n"
$tools = @(
    @{
        name = 'search_mcp'
        description = "Find integrations by name or keyword. A unique match starts that server and lists its live tools and schemas. Omit query to list servers without starting them.`n$summary"
        inputSchema = @{ type = 'object'; properties = @{ query = @{ type = 'string' } }; additionalProperties = $false }
    }
    @{
        name = 'call_tool'
        description = 'Run one tool found by search_mcp. Check the server, tool and arguments before approving.'
        inputSchema = @{
            type = 'object'; required = @('server', 'tool')
            properties = @{
                server = @{ type = 'string' }
                tool = @{ type = 'string' }
                arguments = @{ type = 'object'; additionalProperties = $true }
            }
            additionalProperties = $false
        }
    }
)

function Expand-Env([string]$Value) {
    [regex]::Replace($Value, '\$\{env:([^}]+)\}', {
        param($Match)
        $name = $Match.Groups[1].Value
        $value = [Environment]::GetEnvironmentVariable($name)
        if ($null -eq $value) { throw "Missing environment variable: $name" }
        $value
    })
}

function Quote-Argument([string]$Value) {
    # Windows PowerShell lacks ProcessStartInfo.ArgumentList. Escape quotes and trailing backslashes.
    if ($Value -and $Value -notmatch '[\s"]') { return $Value }
    '"' + (($Value -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Close-Server($Name) {
    $session = $sessions[$Name]
    if (!$session) { return }
    $sessions.Remove($Name)
    $proc = $session.Process
    try {
        $proc.StandardInput.Close()
        if (!$proc.WaitForExit(1000)) { $proc.Kill() }
    } catch {
        [Console]::Error.WriteLine("Error closing ${Name}: $_")
    } finally {
        $proc.Dispose()
    }
}

function Send-Server($Session, $Message) {
    $Session.Process.StandardInput.WriteLine((Json $Message))
}

function Request-Server($Session, $Method, $Parameters) {
    $id = ++$script:sequence
    $watch = [Diagnostics.Stopwatch]::StartNew()
    Send-Server $Session @{ jsonrpc = '2.0'; id = $id; method = $Method; params = $Parameters }
    while ($true) {
        $remaining = $TimeoutSeconds * 1000 - $watch.ElapsedMilliseconds
        $read = $Session.Process.StandardOutput.ReadLineAsync()
        if ($remaining -le 0 -or !$read.Wait([int]$remaining)) { throw "$Method timed out." }
        if ($null -eq $read.Result) { throw "Server closed stdout during $Method." }
        $reply = Read-Json $read.Result
        if ($reply.jsonrpc -ne '2.0') { throw 'Invalid JSON-RPC message from server.' }
        if ($null -eq $reply.id) { continue }
        if ($reply.method) {
            $response = @{ jsonrpc = '2.0'; id = $reply.id }
            if ($reply.method -eq 'ping') { $response.result = @{} }
            else { $response.error = @{ code = -32601; message = 'Unsupported client request' } }
            Send-Server $Session $response
            continue
        }
        if ($reply.id -ne $id) { throw 'Unexpected response ID.' }
        if ($reply.error) { throw "MCP error $($reply.error.code): $($reply.error.message)" }
        if ($null -eq $reply.result) { throw "Missing result for $Method." }
        return $reply.result
    }
}

function Get-Session($Name) {
    if ($sessions.ContainsKey($Name)) {
        if (!$sessions[$Name].Process.HasExited) { return $sessions[$Name] }
        Close-Server $Name
    }
    $cfg = $servers[$Name]
    $start = [Diagnostics.ProcessStartInfo]::new()
    $start.FileName = Expand-Env $cfg.command
    $launchArgs = $cfg.args
    if ($start.FileName -in @('npx', 'npx.cmd')) {
        # Run npm's CLI directly so no arguments are interpreted by cmd.exe.
        $npmDir = Split-Path (Get-Command npx.cmd -CommandType Application -ErrorAction Stop).Source
        $cli = Join-Path $npmDir 'node_modules\npm\bin\npx-cli.js'
        if (![IO.File]::Exists($cli)) { throw "Cannot locate npm's npx-cli.js beside npx.cmd." }
        $start.FileName = (Get-Command node.exe -CommandType Application -ErrorAction Stop).Source
        $launchArgs = @($cli) + @($cfg.args)
    }
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardInput = $true
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = $utf8
    $start.WorkingDirectory = $PSScriptRoot
    $start.Arguments = $(foreach ($arg in $launchArgs) { Quote-Argument (Expand-Env $arg) }) -join ' '
    foreach ($item in $cfg.env.PSObject.Properties) {
        $start.EnvironmentVariables[$item.Name] = Expand-Env $item.Value
    }
    $session = @{ Process = [Diagnostics.Process]::Start($start); LastUsed = [datetime]::UtcNow }
    $sessions[$Name] = $session
    $init = Request-Server $session 'initialize' @{
        protocolVersion = $versions[0]; capabilities = @{}; clientInfo = $identity
    }
    if ($init.protocolVersion -notin $versions -or $null -eq $init.capabilities.tools) {
        throw 'Server did not negotiate a supported MCP tools connection.'
    }
    Send-Server $session @{ jsonrpc = '2.0'; method = 'notifications/initialized' }
    return $session
}

function Invoke-Tool($Params) {
    $a = $Params.arguments
    if ($Params.name -ceq 'search_mcp') {
        if ($null -ne $a.query -and $a.query -isnot [string]) { throw 'Expected a string query.' }
        $query = ([string]$a.query).Trim()
        $found = @($catalog | Where-Object {
            $_.name.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -ge 0 -or
            $_.description.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -ge 0
        })
        if ($servers.ContainsKey($query)) { $name = $query }
        elseif ($query -and $found.Count -eq 1) { $name = $found[0].name }
        else { return Text-Result (Json @{ servers = $found }) }
    } elseif ($Params.name -ceq 'call_tool') {
        $name = $a.server
        if ($name -isnot [string] -or !$servers.ContainsKey($name)) { throw 'Unknown server. Use search_mcp first.' }
        if ($a.tool -isnot [string] -or [string]::IsNullOrWhiteSpace($a.tool)) { throw 'Expected a tool name.' }
        $payload = @{}
        if ($null -ne $a.arguments) {
            if ($a.arguments -isnot [pscustomobject]) { throw 'Expected arguments to be an object.' }
            $payload = $a.arguments
        }
    } else { throw 'Unknown proxy tool.' }

    try {
        $session = Get-Session $name
        if ($Params.name -ceq 'call_tool') {
            $result = Request-Server $session 'tools/call' @{ name = $a.tool; arguments = $payload }
            if ($result.content -isnot [array]) { throw 'Expected content from tools/call.' }
            return $result
        }
        $page = @{}
        $seen = [Collections.Generic.HashSet[string]]::new()
        $live = @(do {
            $batch = Request-Server $session 'tools/list' $page
            if ($batch.tools -isnot [array]) { throw 'Expected tools from tools/list.' }
            $batch.tools
            $page.cursor = $batch.nextCursor
            if ($page.cursor -and !$seen.Add($page.cursor)) { throw 'Repeated tools/list cursor.' }
        } while ($page.cursor))
        return Text-Result (Json @{ server = $name; tools = $live })
    } catch {
        Close-Server $name
        throw "${name}: $($_.Exception.Message)"
    } finally {
        if ($sessions.ContainsKey($name)) { $sessions[$name].LastUsed = [datetime]::UtcNow }
    }
}

function Handle-Request($Request) {
    $response = @{ jsonrpc = '2.0'; id = $Request.id }
    switch -CaseSensitive ($Request.method) {
        'initialize' {
            $version = $Request.params.protocolVersion
            if ($version -notin $versions) { $version = $versions[0] }
            $response.result = @{
                protocolVersion = $version; serverInfo = $identity; capabilities = @{ tools = @{} }
            }
        }
        'ping' { $response.result = @{} }
        'tools/list' { $response.result = @{ tools = $tools } }
        'tools/call' {
            try { $response.result = Invoke-Tool $Request.params }
            catch { $response.result = Text-Result $_.Exception.Message $true }
        }
        default { $response.error = @{ code = -32601; message = 'Method not found' } }
    }
    return $response
}

# Console.In is synchronized and can block even on ReadLineAsync, preventing idle shutdown.
$reader = [IO.StreamReader]::new([Console]::OpenStandardInput(), $utf8)
try {
    while ($true) {
        $next = $reader.ReadLineAsync()
        do {
            $ready = $next.Wait(1000)
            foreach ($name in @($sessions.Keys)) {
                if (([datetime]::UtcNow - $sessions[$name].LastUsed).TotalSeconds -ge $IdleSeconds) {
                    Close-Server $name
                }
            }
        } until ($ready)
        if ($null -eq $next.Result) { break }
        try { $request = Read-Json $next.Result }
        catch {
            [Console]::WriteLine('{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}')
            continue
        }
        if ($null -eq $request.id) { continue }
        if ($request.jsonrpc -ne '2.0' -or $request.method -isnot [string]) {
            $response = @{ jsonrpc = '2.0'; id = $request.id; error = @{ code = -32600; message = 'Invalid request' } }
        } else { $response = Handle-Request $request }
        [Console]::WriteLine((Json $response))
    }
} finally {
    foreach ($name in @($sessions.Keys)) { Close-Server $name }
    $reader.Dispose()
}
