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
    if ($Cfg.type -eq 'http') {
        $uri = $Cfg.url -as [uri]
        if ($Cfg.url -isnot [string] -or !$uri.IsAbsoluteUri -or $uri.Scheme -notin @('http', 'https') -or
            !$uri.Host -or $uri.UserInfo -or $uri.Fragment) {
            throw "Server '$Name' needs an absolute HTTP or HTTPS URL without credentials or a fragment."
        }
        if ($null -ne $Cfg.headers -and $Cfg.headers -isnot [pscustomobject]) {
            throw "Server '$Name' expects headers as an object."
        }
        foreach ($header in $Cfg.headers.PSObject.Properties) {
            if ($header.Value -isnot [string] -or $header.Name -in @(
                'Accept', 'Host', 'Content-Type', 'Content-Length', 'Transfer-Encoding',
                'Mcp-Session-Id', 'MCP-Protocol-Version')) {
                throw "Server '$Name' has an invalid or reserved HTTP header '$($header.Name)'."
            }
        }
    } elseif (($Cfg.type -and $Cfg.type -notin @('stdio', 'local')) -or [string]::IsNullOrWhiteSpace($Cfg.command)) {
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

function New-HttpSession($Cfg) {
    Add-Type -AssemblyName System.Net.Http
    $handler = [System.Net.Http.HttpClientHandler]::new()
    $handler.AllowAutoRedirect = $false
    $handler.UseCookies = $false
    $client = [System.Net.Http.HttpClient]::new($handler)
    try {
        $client.BaseAddress = [uri]$Cfg.url
        $client.Timeout = [timespan]::FromSeconds($TimeoutSeconds)
        $headers = $client.DefaultRequestHeaders
        $headers.Accept.ParseAdd('application/json, text/event-stream')
        foreach ($header in $Cfg.headers.PSObject.Properties) {
            $value = Expand-Env $header.Value
            if ($value -match '[\r\n]') { throw "Invalid HTTP header '$($header.Name)'." }
            try { $headers.Add($header.Name, $value) }
            catch { throw "Invalid HTTP header '$($header.Name)'." }
        }
        return @{ Client = $client }
    } catch {
        $client.Dispose()
        throw
    }
}

function Send-Http($Session, $Message) {
    $client = $Session.Client
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::Post, $client.BaseAddress)
    $response = $null
    try {
        $request.Content = [System.Net.Http.StringContent]::new((Json $Message), $utf8, 'application/json')
        $mode = [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead
        try {
            $response = $client.SendAsync($request, $mode).GetAwaiter().GetResult()
        } catch [OperationCanceledException] {
            throw 'MCP HTTP request timed out waiting for response headers.'
        } catch [System.Net.Http.HttpRequestException] {
            throw "MCP HTTP request failed: $($_.Exception.GetBaseException().Message)"
        }
        if (!$response.IsSuccessStatusCode) {
            if ([int]$response.StatusCode -eq 404 -and $Session.HasSessionId) {
                $Session.HasSessionId = $false
                throw 'HTTP 404: MCP session expired. The next request will initialize a new session.'
            }
            throw "MCP server returned HTTP $([int]$response.StatusCode)."
        }
        if (!$Message.method -or $null -eq $Message.id) {
            if ([int]$response.StatusCode -ne 202) { throw 'Expected HTTP 202 for MCP notification or response.' }
            return
        }
        if ($Message.method -eq 'initialize' -and $response.Headers.Contains('Mcp-Session-Id')) {
            $ids = @($response.Headers.GetValues('Mcp-Session-Id'))
            if ($ids.Count -ne 1 -or $ids[0] -notmatch '^[!-~]+$') { throw 'Invalid MCP session ID.' }
            $client.DefaultRequestHeaders.Add('Mcp-Session-Id', $ids[0])
            $Session.HasSessionId = $true
        }
        # The request loop owns the response until it receives the matching JSON-RPC ID.
        $result = $response
        $response = $null
        return $result
    } finally {
        if ($response) { $response.Dispose() }
        $request.Dispose()
    }
}

function Wait-Reply($Task, $Watch, $Method) {
    $remaining = $TimeoutSeconds * 1000 - $Watch.ElapsedMilliseconds
    if ($remaining -le 0 -or !$Task.Wait([int]$remaining)) { throw "$Method timed out." }
    return $Task.GetAwaiter().GetResult()
}

function Read-Event($Reader, $Watch, $Method) {
    $data = [Text.StringBuilder]::new()
    while ($true) {
        $line = Wait-Reply $Reader.ReadLineAsync() $Watch $Method
        if ($null -eq $line) { throw "MCP event stream closed during $Method." }
        if (!$line.Length) {
            if ($data.Length) { return $data.ToString() }
            continue
        }
        if ($line -cmatch '^data: ?(.*)$') {
            if ($data.Length) { [void]$data.Append("`n") }
            [void]$data.Append($Matches[1])
        }
    }
}

function Close-Server($Name) {
    $session = $sessions[$Name]
    if (!$session) { return }
    $sessions.Remove($Name)
    if ($session.Client) {
        $cancel = $null
        $reply = $null
        try {
            if ($session.HasSessionId) {
                $cancel = [Threading.CancellationTokenSource]::new(2000)
                $reply = $session.Client.DeleteAsync($session.Client.BaseAddress, $cancel.Token).GetAwaiter().GetResult()
                if (!$reply.IsSuccessStatusCode -and [int]$reply.StatusCode -notin @(404, 405)) {
                    throw "HTTP $([int]$reply.StatusCode)"
                }
            }
        } catch {
            [Console]::Error.WriteLine("Error closing HTTP session ${Name}: $_")
        } finally {
            if ($reply) { $reply.Dispose() }
            if ($cancel) { $cancel.Dispose() }
            $session.Client.Dispose()
        }
        return
    }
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
    if ($Session.Client) { return Send-Http $Session $Message }
    $Session.Process.StandardInput.WriteLine((Json $Message))
}

function Request-Server($Session, $Method, $Parameters) {
    $id = ++$script:sequence
    $watch = [Diagnostics.Stopwatch]::StartNew()
    $http = Send-Server $Session @{ jsonrpc = '2.0'; id = $id; method = $Method; params = $Parameters }
    $events = $null
    try {
        if ($http) {
            switch ($http.Content.Headers.ContentType.MediaType) {
                'application/json' { $body = Wait-Reply $http.Content.ReadAsStringAsync() $watch $Method }
                'text/event-stream' {
                    $stream = Wait-Reply $http.Content.ReadAsStreamAsync() $watch $Method
                    $events = [IO.StreamReader]::new($stream, $utf8)
                }
                default { throw "Expected a JSON or SSE response during $Method." }
            }
        }
        while ($true) {
            if ($events) {
                $body = Read-Event $events $watch $Method
            } elseif (!$http) {
                $body = Wait-Reply $Session.Process.StandardOutput.ReadLineAsync() $watch $Method
                if ($null -eq $body) { throw "Server closed stdout during $Method." }
            }
            $reply = Read-Json $body
            if ($reply.jsonrpc -ne '2.0') { throw 'Invalid JSON-RPC message from server.' }
            if ($http -and !$events -and ($null -eq $reply.id -or $reply.method)) {
                throw 'Expected a JSON-RPC response from the HTTP server.'
            }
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
    } finally {
        if ($events) { $events.Dispose() }
        if ($http) { $http.Dispose() }
    }
}

function New-StdioSession($Cfg) {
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
    return @{ Process = [Diagnostics.Process]::Start($start) }
}

function Get-Session($Name) {
    if ($sessions.ContainsKey($Name)) {
        if ($sessions[$Name].Client -or !$sessions[$Name].Process.HasExited) { return $sessions[$Name] }
        Close-Server $Name
    }
    $cfg = $servers[$Name]
    $session = if ($cfg.type -eq 'http') { New-HttpSession $cfg } else { New-StdioSession $cfg }
    $session.LastUsed = [datetime]::UtcNow
    $sessions[$Name] = $session
    $init = Request-Server $session 'initialize' @{
        protocolVersion = $versions[0]; capabilities = @{}; clientInfo = $identity
    }
    if ($init.protocolVersion -notin $versions -or $null -eq $init.capabilities.tools) {
        throw 'Server did not negotiate a supported MCP tools connection.'
    }
    if ($session.Client) {
        $session.Client.DefaultRequestHeaders.Add('MCP-Protocol-Version', $init.protocolVersion)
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
