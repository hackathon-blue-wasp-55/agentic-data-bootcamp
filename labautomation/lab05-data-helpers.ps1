# Lab 05 data plane for global-event-deploy.ps1: loads the lab data, turns on monitoring and grants every
# event participant read-only access, signed in as the console's deploying identity with Microsoft Entra
# tokens. Dot-source it after bootcamp-lab-helpers.ps1. Everything here runs on the MicroHack runner, which
# has PowerShell 7 and Az.Accounts but no Python, psql or sqlcmd, so each store uses what PowerShell ships:
#   Azure SQL Database  System.Data.SqlClient (part of PowerShell 7) with an access token;
#   PostgreSQL          a minimal client for the PostgreSQL wire protocol (TLS, token as password, simple
#                       queries) on .NET sockets, so nothing is downloaded or installed at run time;
#   Cosmos DB           the NoSQL REST API with an Entra token (type=aad).
# Every step is safe to rerun: finished work is detected and skipped, grants converge, and participants
# added to the event later get access on the next run.

Set-StrictMode -Version Latest

$Lab05ScriptRoot = Join-Path $PSScriptRoot 'lab05'
$Lab05SqlResource = 'https://database.windows.net/'
$Lab05PostgresResource = 'https://ossrdbms-aad.database.windows.net'
$Lab05CosmosApiVersion = '2024-11-15'
$Lab05CosmosOrders = 100000
$Lab05CosmosLoadThroughput = 10000
$Lab05CosmosScenarioDay = [datetime]::new(2026, 11, 24, 0, 0, 0, [DateTimeKind]::Utc)

function Get-LabExceptionMessage {
    param([Parameter(Mandatory)][object]$ErrorRecord)
    $exception = if ($ErrorRecord -is [System.Management.Automation.ErrorRecord]) { $ErrorRecord.Exception } else { $ErrorRecord }
    while ($null -ne $exception.InnerException -and
        ($exception -is [System.Management.Automation.MethodInvocationException] -or $exception -is [AggregateException])) {
        $exception = $exception.InnerException
    }
    return $exception.Message
}

function Get-LabResourceToken {
    param([Parameter(Mandatory)][string]$ResourceUrl)
    if (Get-Command -Name Update-MhhToken -ErrorAction SilentlyContinue) { Update-MhhToken | Out-Null }
    try {
        $access = Get-AzAccessToken -ResourceUrl $ResourceUrl -ErrorAction Stop -WarningAction SilentlyContinue
    }
    catch {
        throw "The deploying identity cannot get a Microsoft Entra token for '$ResourceUrl': $(Get-LabExceptionMessage $_)"
    }
    if ($access.Token -is [securestring]) { return [Net.NetworkCredential]::new('', $access.Token).Password }
    return [string]$access.Token
}

# ------------------------------------------------------------------------------------- Azure SQL Database

function ConvertTo-LabSqlSid {
    # The SID Azure SQL stores for a Microsoft Entra principal: the GUID's bytes in uniqueidentifier order,
    # which is also .NET's Guid.ToByteArray() order.
    param([Parameter(Mandatory)][string]$ObjectId)
    return ([guid]$ObjectId).ToByteArray()
}

function Split-LabTsqlBatch {
    param([Parameter(Mandatory)][string]$Text)
    @($Text -split '(?im)^[ \t]*GO[ \t]*\r?$' | Where-Object { $_.Trim() })
}

function New-LabSqlConnectionString {
    param([Parameter(Mandatory)][string]$Server, [Parameter(Mandatory)][string]$Database)
    # PowerShell treats a connection string builder as a dictionary: $builder.DataSource = ... would add the
    # unknown keyword 'DataSource' and throw. Set each value by its SqlClient keyword instead.
    $builder = [System.Data.SqlClient.SqlConnectionStringBuilder]::new()
    $builder['Data Source'] = "tcp:$Server,1433"
    $builder['Initial Catalog'] = $Database
    $builder['Encrypt'] = $true
    $builder['TrustServerCertificate'] = $false
    $builder['Connect Timeout'] = 60
    $builder['Application Name'] = 'agentic-data-bootcamp'
    return $builder.ConnectionString
}

function Open-LabSqlConnection {
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Database,
        [int]$TimeoutSeconds = 600
    )
    if (-not ('System.Data.SqlClient.SqlConnection' -as [type])) {
        throw 'System.Data.SqlClient is not available in this PowerShell. Run the hook with PowerShell 7.'
    }
    $connectionString = New-LabSqlConnectionString -Server $Server -Database $Database
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $connection = [System.Data.SqlClient.SqlConnection]::new($connectionString)
        $connection.AccessToken = Get-LabResourceToken -ResourceUrl $Lab05SqlResource
        try {
            $connection.Open()
            return $connection
        }
        catch {
            $message = Get-LabExceptionMessage $_
            $connection.Dispose()
            # A paused serverless database answers with 40613 while it resumes; a new administrator, server or
            # firewall rule can take a few minutes to take effect.
            if ([DateTimeOffset]::UtcNow -ge $deadline) {
                throw "Cannot sign in to Azure SQL Database '$Database' on '$Server' as the deploying identity: $message"
            }
            Write-LabLog "Azure SQL Database '$Database' is not ready for the deploying identity yet ($message); retrying in 20 s."
            Start-Sleep -Seconds 20
        }
    }
}

function Invoke-LabSqlCommand {
    param(
        [Parameter(Mandatory)][System.Data.Common.DbConnection]$Connection,
        [Parameter(Mandatory)][string]$CommandText,
        [hashtable]$Parameters = @{},
        [switch]$Scalar,
        [int]$TimeoutSeconds = 1800
    )
    $command = $Connection.CreateCommand()
    try {
        $command.CommandText = $CommandText
        $command.CommandTimeout = $TimeoutSeconds
        foreach ($name in $Parameters.Keys) {
            $parameter = $command.CreateParameter()
            $parameter.ParameterName = $name
            $parameter.Value = $Parameters[$name]
            [void]$command.Parameters.Add($parameter)
        }
        try {
            if ($Scalar) { return $command.ExecuteScalar() }
            [void]$command.ExecuteNonQuery()
        }
        catch { throw (Get-LabExceptionMessage $_) }
    }
    finally { $command.Dispose() }
}

function Invoke-LabSqlScript {
    param([Parameter(Mandatory)][System.Data.Common.DbConnection]$Connection, [Parameter(Mandatory)][string]$Path)
    foreach ($batch in Split-LabTsqlBatch -Text (Get-Content -Path $Path -Raw)) {
        Invoke-LabSqlCommand -Connection $Connection -CommandText $batch
    }
}

function Initialize-Lab05Sql {
    param(
        [Parameter(Mandatory)][string]$Server,
        [Parameter(Mandatory)][string]$Database,
        [AllowEmptyCollection()][object[]]$Participants = @()
    )
    $connection = Open-LabSqlConnection -Server $Server -Database $Database
    try {
        $seeded = Invoke-LabSqlCommand -Connection $connection -Scalar -CommandText "SELECT CASE WHEN OBJECT_ID(N'bootcamp.Scenario', N'U') IS NULL THEN 0 ELSE 1 END"
        if ([int]$seeded -eq 0) {
            Write-LabLog 'Azure SQL Database: loading 300,000 orders.'
            # One transaction: a run that fails half-way leaves nothing behind, so the next run starts clean.
            Invoke-LabSqlCommand -Connection $connection -CommandText 'SET XACT_ABORT ON; BEGIN TRANSACTION;'
            try {
                Invoke-LabSqlScript -Connection $connection -Path (Join-Path $Lab05ScriptRoot 'sql/00-setup.sql')
                Invoke-LabSqlCommand -Connection $connection -CommandText 'COMMIT TRANSACTION;'
            }
            catch {
                try { Invoke-LabSqlCommand -Connection $connection -CommandText 'IF @@TRANCOUNT > 0 ROLLBACK TRANSACTION;' } catch { Write-Verbose 'Rollback skipped.' }
                throw
            }
        }
        else {
            Write-LabLog 'Azure SQL Database: the orders are already loaded.'
        }
        Write-LabLog 'Azure SQL Database: turning on Database Hub monitoring and the read-only participant role.'
        Invoke-LabSqlScript -Connection $connection -Path (Join-Path $Lab05ScriptRoot 'sql/01-enable-database-hub.sql')
        Invoke-LabSqlScript -Connection $connection -Path (Join-Path $Lab05ScriptRoot 'sql/02-participant-role.sql')
        # WITH SID ... TYPE = E creates the user from its object ID without a Microsoft Graph lookup, which a
        # service principal could only make with Graph permissions on the server's identity.
        $grant = @'
SET NOCOUNT ON;
IF DATABASE_PRINCIPAL_ID(@name) IS NULL AND NOT EXISTS (SELECT 1 FROM sys.database_principals WHERE sid = @sid)
BEGIN
    DECLARE @create nvarchar(max) = N'CREATE USER ' + QUOTENAME(@name) + N' WITH SID = ' + CONVERT(varchar(max), @sid, 1) + N', TYPE = E;';
    EXEC (@create);
END;
DECLARE @member sysname = COALESCE((SELECT TOP (1) name FROM sys.database_principals WHERE sid = @sid), @name);
IF NOT EXISTS (
    SELECT 1 FROM sys.database_role_members AS rm
    JOIN sys.database_principals AS r ON r.principal_id = rm.role_principal_id
    JOIN sys.database_principals AS m ON m.principal_id = rm.member_principal_id
    WHERE r.name = N'lab_participant' AND m.name = @member)
BEGIN
    DECLARE @add nvarchar(max) = N'ALTER ROLE lab_participant ADD MEMBER ' + QUOTENAME(@member) + N';';
    EXEC (@add);
END;
'@
        foreach ($participant in $Participants) {
            Invoke-LabSqlCommand -Connection $connection -CommandText $grant -Parameters @{
                '@name' = [string]$participant.UserPrincipalName
                '@sid'  = [byte[]](ConvertTo-LabSqlSid -ObjectId $participant.Id)
            }
        }
        Write-LabLog "Azure SQL Database: $(@($Participants).Count) participant(s) have read-only access."
    }
    finally { $connection.Dispose() }
}

# --------------------------------------------------------------------------------------------- PostgreSQL

function ConvertTo-LabPgLiteral {
    param([Parameter(Mandatory)][AllowEmptyString()][string]$Value)
    return "'" + $Value.Replace("'", "''") + "'"
}

function ConvertTo-LabPgIdentifier {
    param([Parameter(Mandatory)][string]$Value)
    return '"' + $Value.Replace('"', '""') + '"'
}

function Write-LabPgMessage {
    param([Parameter(Mandatory)][System.IO.Stream]$Channel, [string]$Type = '', [byte[]]$Payload = [byte[]]::new(0))
    $frame = [System.IO.MemoryStream]::new()
    if ($Type) { $frame.WriteByte([byte][char]$Type) }
    $frame.Write([BitConverter]::GetBytes([System.Net.IPAddress]::HostToNetworkOrder([int]($Payload.Length + 4))), 0, 4)
    $frame.Write($Payload, 0, $Payload.Length)
    $bytes = $frame.ToArray()
    $Channel.Write($bytes, 0, $bytes.Length)
    $Channel.Flush()
}

function Read-LabPgBytes {
    param([Parameter(Mandatory)][System.IO.Stream]$Channel, [Parameter(Mandatory)][int]$Count)
    $buffer = [byte[]]::new($Count)
    $offset = 0
    while ($offset -lt $Count) {
        $read = $Channel.Read($buffer, $offset, $Count - $offset)
        if ($read -le 0) { throw 'The PostgreSQL server closed the connection.' }
        $offset += $read
    }
    return , $buffer
}

function Read-LabPgMessage {
    param([Parameter(Mandatory)][System.IO.Stream]$Channel)
    $header = Read-LabPgBytes -Channel $Channel -Count 5
    $length = [System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($header, 1))
    if ($length -lt 4 -or $length -gt 1GB) { throw 'Malformed PostgreSQL message.' }
    $body = if ($length -gt 4) { Read-LabPgBytes -Channel $Channel -Count ($length - 4) } else { , [byte[]]::new(0) }
    return [pscustomobject]@{ Type = [string][char]$header[0]; Body = $body }
}

function Read-LabPgString {
    param([Parameter(Mandatory)][byte[]]$Data, [Parameter(Mandatory)][ref]$Offset)
    $start = [int]$Offset.Value
    $end = [Array]::IndexOf($Data, [byte]0, $start)
    if ($end -lt 0) { throw 'Malformed PostgreSQL message.' }
    $Offset.Value = $end + 1
    return [Text.Encoding]::UTF8.GetString($Data, $start, $end - $start)
}

function Format-LabPgError {
    param([Parameter(Mandatory)][byte[]]$Body)
    # Field codes are case-sensitive: C is the error code, c a column name.
    $fields = [System.Collections.Generic.Dictionary[string, string]]::new([StringComparer]::Ordinal)
    $offset = 0
    while ($offset -lt $Body.Length -and $Body[$offset] -ne 0) {
        $code = [string][char]$Body[$offset]
        $offset++
        $fields[$code] = Read-LabPgString -Data $Body -Offset ([ref]$offset)
    }
    $text = 'PostgreSQL'
    foreach ($code in 'S', 'C') { if ($fields.ContainsKey($code)) { $text += " $($fields[$code])" } }
    if ($fields.ContainsKey('M')) { $text += ": $($fields['M'])" }
    if ($fields.ContainsKey('D')) { $text += " $($fields['D'])" }
    if ($fields.ContainsKey('H')) { $text += " Hint: $($fields['H'])" }
    return $text
}

function New-LabPgPayload {
    param([AllowEmptyCollection()][object[]]$Part = @())
    $bytes = [System.Collections.Generic.List[byte]]::new()
    foreach ($item in $Part) {
        if ($item -is [int]) { $bytes.AddRange([BitConverter]::GetBytes([System.Net.IPAddress]::HostToNetworkOrder($item))) }
        else {
            $bytes.AddRange([Text.Encoding]::UTF8.GetBytes([string]$item))
            $bytes.Add(0)
        }
    }
    return , $bytes.ToArray()
}

function Open-LabPgConnection {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$User,
        # A Microsoft Entra access token; Azure Database for PostgreSQL takes it in place of a password.
        [Parameter(Mandatory)][string]$AccessToken,
        [int]$Port = 5432,
        [int]$QueryTimeoutSeconds = 1800,
        # Local tests against a server with a self-signed certificate only.
        [switch]$SkipCertificateCheck
    )
    $tcp = [System.Net.Sockets.TcpClient]::new()
    try {
        try {
            if (-not $tcp.ConnectAsync($HostName, $Port).Wait([TimeSpan]::FromSeconds(30))) { throw "timed out connecting to ${HostName}:$Port" }
        }
        catch { throw "Cannot reach PostgreSQL at ${HostName}:${Port}: $(Get-LabExceptionMessage $_)" }
        $network = $tcp.GetStream()
        $network.ReadTimeout = $QueryTimeoutSeconds * 1000
        $network.WriteTimeout = 60000
        # SSLRequest; Azure Database for PostgreSQL requires TLS.
        Write-LabPgMessage -Channel $network -Payload (New-LabPgPayload -Part @(80877103))
        $answer = $network.ReadByte()
        if ($answer -ne [int][char]'S') { throw "PostgreSQL at $HostName did not accept a TLS connection." }
        $validate = if ($SkipCertificateCheck) { [System.Net.Security.RemoteCertificateValidationCallback] { $true } } else { $null }
        $tls = [System.Net.Security.SslStream]::new($network, $false, $validate)
        $tls.AuthenticateAsClient($HostName)
        # StartupMessage: protocol 3.0 and the session parameters.
        Write-LabPgMessage -Channel $tls -Payload (New-LabPgPayload -Part @(196608, 'user', $User, 'database', $Database,
                'application_name', 'agentic-data-bootcamp', 'client_encoding', 'UTF8', ''))
        while ($true) {
            $message = Read-LabPgMessage -Channel $tls
            if ($message.Type -ceq 'R') {
                $method = [System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($message.Body, 0))
                if ($method -eq 3) {
                    # Microsoft Entra sign-in: the access token is the cleartext password, inside TLS.
                    Write-LabPgMessage -Channel $tls -Type 'p' -Payload (New-LabPgPayload -Part @($AccessToken))
                }
                elseif ($method -ne 0) { throw "PostgreSQL asked for authentication method $method; only Microsoft Entra token sign-in is supported." }
            }
            elseif ($message.Type -ceq 'E') { throw (Format-LabPgError -Body $message.Body) }
            elseif ($message.Type -ceq 'Z') { break }
        }
        return [pscustomobject]@{ Tcp = $tcp; Channel = $tls; HostName = $HostName; Database = $Database }
    }
    catch {
        $tcp.Dispose()
        throw
    }
}

function Invoke-LabPgQuery {
    # Simple query protocol: several statements in one call run as one transaction unless they include
    # transaction control. Returns the rows of the last result set as arrays of strings (NULL as $null).
    param([Parameter(Mandatory)][object]$Connection, [Parameter(Mandatory)][string]$Sql)
    $channel = $Connection.Channel
    Write-LabPgMessage -Channel $channel -Type 'Q' -Payload (New-LabPgPayload -Part @($Sql))
    $rows = [System.Collections.Generic.List[object]]::new()
    $failure = $null
    while ($true) {
        $message = Read-LabPgMessage -Channel $channel
        $type = $message.Type
        $body = $message.Body
        if ($type -ceq 'T') { $rows = [System.Collections.Generic.List[object]]::new() }
        elseif ($type -ceq 'D') {
            $count = [System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt16($body, 0))
            $offset = 2
            $values = [object[]]::new($count)
            for ($i = 0; $i -lt $count; $i++) {
                $size = [System.Net.IPAddress]::NetworkToHostOrder([BitConverter]::ToInt32($body, $offset))
                $offset += 4
                if ($size -ge 0) {
                    $values[$i] = [Text.Encoding]::UTF8.GetString($body, $offset, $size)
                    $offset += $size
                }
            }
            $rows.Add($values)
        }
        elseif ($type -ceq 'E') { $failure = Format-LabPgError -Body $body }
        elseif ($type -ceq 'G' -or $type -ceq 'W') {
            Write-LabPgMessage -Channel $channel -Type 'f' -Payload (New-LabPgPayload -Part @('COPY is not supported by this client.'))
        }
        elseif ($type -ceq 'Z') { break }
    }
    if ($failure) { throw $failure }
    return , $rows.ToArray()
}

function Close-LabPgConnection {
    param([AllowNull()][object]$Connection)
    if ($null -eq $Connection) { return }
    try { Write-LabPgMessage -Channel $Connection.Channel -Type 'X' } catch { Write-Verbose 'The server had already closed the connection.' }
    $Connection.Channel.Dispose()
    $Connection.Tcp.Dispose()
}

function Connect-LabPostgres {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$User,
        [int]$TimeoutSeconds = 600
    )
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        try {
            return Open-LabPgConnection -HostName $HostName -Database $Database -User $User `
                -AccessToken (Get-LabResourceToken -ResourceUrl $Lab05PostgresResource)
        }
        catch {
            # A server that has just started, or an administrator or firewall rule added minutes ago, can
            # refuse the first sign-ins.
            $message = Get-LabExceptionMessage $_
            if ([DateTimeOffset]::UtcNow -ge $deadline) {
                throw "Cannot sign in to PostgreSQL database '$Database' on '$HostName' as '$User': $message"
            }
            Write-LabLog "PostgreSQL database '$Database' is not ready for '$User' yet ($message); retrying in 20 s."
            Start-Sleep -Seconds 20
        }
    }
}

function Get-LabPostgresAdministratorName {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$ServerName,
        [Parameter(Mandatory)][string]$ObjectId
    )
    # The role name an Entra administrator signs in with: the principal name lab05-shared.bicep registered.
    $uri = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.DBforPostgreSQL/" +
        "flexibleServers/$ServerName/administrators/${ObjectId}?api-version=$LabPostgresApiVersion"
    $name = [string](Get-LabValue (Get-LabValue (Invoke-LabRestRequest -Audience Arm -Uri $uri).Body 'properties') 'principalName')
    if (-not $name) { throw "PostgreSQL server '$ServerName' reports no principal name for the administrator $ObjectId." }
    return $name
}

function Initialize-Lab05Postgres {
    param(
        [Parameter(Mandatory)][string]$HostName,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][string]$AdministratorName,
        [AllowEmptyCollection()][object[]]$Participants = @()
    )
    $connection = Connect-LabPostgres -HostName $HostName -Database $Database -User $AdministratorName
    try {
        $seeded = (Invoke-LabPgQuery -Connection $connection -Sql "SELECT to_regclass('payments.scenario') IS NOT NULL")[0][0]
        if ($seeded -ne 't') {
            Write-LabLog 'PostgreSQL: loading 2,000,000 payments (a few minutes).'
            # One query, so one transaction: a run that fails half-way leaves nothing behind.
            Invoke-LabPgQuery -Connection $connection -Sql (Get-Content -Path (Join-Path $Lab05ScriptRoot 'postgresql/00-setup.sql') -Raw) | Out-Null
        }
        else {
            Write-LabLog 'PostgreSQL: the payments are already loaded.'
        }
        Invoke-LabPgQuery -Connection $connection -Sql (Get-Content -Path (Join-Path $Lab05ScriptRoot 'postgresql/02-participant-role.sql') -Raw) | Out-Null
        try {
            Invoke-LabPgQuery -Connection $connection -Sql (Get-Content -Path (Join-Path $Lab05ScriptRoot 'postgresql/03-organizer-access.sql') -Raw) | Out-Null
        }
        catch {
            Write-Warning ("PostgreSQL: organizers who add themselves as administrators can't create or drop the lab index " +
                "($(Get-LabExceptionMessage $_)). Participants are not affected.")
        }
    }
    finally { Close-LabPgConnection -Connection $connection }

    # Entra roles are created in the postgres database. pgaadauth_create_principal_with_oid maps a role to an
    # object ID without a name lookup; participants sign in with their account name as user name.
    $admin = Connect-LabPostgres -HostName $HostName -Database 'postgres' -User $AdministratorName
    try {
        $names = @($Participants | ForEach-Object { [string]$_.UserPrincipalName })
        $existing = @()
        if ($names.Count -gt 0) {
            $list = ($names | ForEach-Object { ConvertTo-LabPgLiteral $_ }) -join ', '
            $roles = Invoke-LabPgQuery -Connection $admin -Sql "SELECT rolname FROM pg_roles WHERE rolname IN ($list)"
            $existing = @($roles | ForEach-Object { $_[0] })
        }
        foreach ($participant in $Participants) {
            $name = [string]$participant.UserPrincipalName
            if ([Text.Encoding]::UTF8.GetByteCount($name) -gt 63) {
                Write-Warning "PostgreSQL: '$name' is longer than a PostgreSQL role name allows; that participant can't sign in to PostgreSQL."
                continue
            }
            if ($name -notin $existing) {
                Invoke-LabPgQuery -Connection $admin -Sql ("SELECT * FROM pg_catalog.pgaadauth_create_principal_with_oid(" +
                    "$(ConvertTo-LabPgLiteral $name), $(ConvertTo-LabPgLiteral ([string]$participant.Id)), 'user', false, false)") | Out-Null
            }
            Invoke-LabPgQuery -Connection $admin -Sql "GRANT lab_participant TO $(ConvertTo-LabPgIdentifier $name)" | Out-Null
        }
        Write-LabLog "PostgreSQL: $(@($Participants).Count) participant(s) have read-only access."
    }
    finally { Close-LabPgConnection -Connection $admin }
}

# ---------------------------------------------------------------------------------------------- Cosmos DB

function New-LabCosmosOrderJson {
    # One synthetic order, the same for a given number on every run, so reloading overwrites instead of
    # duplicating. Same shape and distributions as the lab's original Python seed: 90 days up to the
    # scenario day the queries use, 7 in 10 orders paid, 20,000 customers.
    param([Parameter(Mandatory)][int]$Number)
    $culture = [Globalization.CultureInfo]::InvariantCulture
    $random = [Random]::new($Number)
    $day = $Lab05CosmosScenarioDay.AddDays(-($Number % 90))
    $orderedAt = $day.AddSeconds(([long]$Number * 7919) % 86400)
    $status = if ($Number % 10 -lt 7) { 'paid' } elseif ($Number % 10 -lt 9) { 'shipped' } else { 'cancelled' }
    $total = [decimal]0
    $lines = for ($i = $random.Next(1, 6); $i -gt 0; $i--) {
        $sku = 'SKU-{0:D4}' -f ($random.Next(400) + 1)
        $quantity = $random.Next(1, 5)
        $price = [Math]::Round([decimal](4 + 176 * $random.NextDouble()), 2)
        $total += $quantity * $price
        '{{"sku":"{0}","qty":{1},"price":{2}}}' -f $sku, $quantity, $price.ToString('0.##', $culture)
    }
    $channel = @('web', 'app', 'store')[$random.Next(3)]
    return ('{{"id":"order-{0:D7}","customerId":"cust-{1:D5}","status":"{2}","orderDay":"{3}","orderedAt":"{4}+00:00",' +
        '"total":{5},"currency":"EUR","channel":"{6}","lines":[{7}]}}') -f $Number, (([long]$Number * 7) % 20000), $status,
        $day.ToString('yyyy-MM-dd', $culture), $orderedAt.ToString("yyyy-MM-dd'T'HH:mm:ss", $culture),
        [Math]::Round($total, 2).ToString('0.##', $culture), $channel, ($lines -join ',')
}

function New-LabCosmosRequest {
    param(
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$Uri,
        [Parameter(Mandatory)][string]$Authorization,
        [Parameter(Mandatory)][string]$PartitionKey,
        [AllowNull()][string]$Json = $null
    )
    $request = [System.Net.Http.HttpRequestMessage]::new([System.Net.Http.HttpMethod]::new($Method), $Uri)
    [void]$request.Headers.TryAddWithoutValidation('authorization', $Authorization)
    [void]$request.Headers.TryAddWithoutValidation('x-ms-date', [DateTime]::UtcNow.ToString('r'))
    [void]$request.Headers.TryAddWithoutValidation('x-ms-version', '2018-12-31')
    [void]$request.Headers.TryAddWithoutValidation('x-ms-documentdb-partitionkey', '["' + $PartitionKey + '"]')
    if ($null -ne $Json) {
        [void]$request.Headers.TryAddWithoutValidation('x-ms-documentdb-is-upsert', 'True')
        $request.Content = [System.Net.Http.ByteArrayContent]::new([Text.Encoding]::UTF8.GetBytes($Json))
        $request.Content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::new('application/json')
    }
    return $request
}

function Get-LabCosmosAuthorization {
    param([Parameter(Mandatory)][string]$Endpoint)
    # The account's own audience first, then the service-wide one, as the Cosmos DB SDKs do.
    $resource = ([uri]$Endpoint).GetLeftPart([UriPartial]::Authority)
    try { $token = Get-LabResourceToken -ResourceUrl $resource }
    catch { $token = Get-LabResourceToken -ResourceUrl 'https://cosmos.azure.com' }
    return [uri]::EscapeDataString("type=aad&ver=1.0&sig=$token")
}

function Test-LabCosmosOrder {
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$CollectionUri,
        [Parameter(Mandatory)][string]$Authorization,
        [Parameter(Mandatory)][int]$Number,
        [int]$TimeoutSeconds = 900
    )
    $id = 'order-{0:D7}' -f $Number
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $request = New-LabCosmosRequest -Method GET -Uri "$CollectionUri/docs/$id" -Authorization $Authorization `
            -PartitionKey ('cust-{0:D5}' -f (([long]$Number * 7) % 20000))
        try {
            $response = $Client.SendAsync($request).GetAwaiter().GetResult()
            try {
                $status = [int]$response.StatusCode
                if ($status -eq 200) { return $true }
                if ($status -eq 404) { return $false }
                $detail = "HTTP $status $($response.Content.ReadAsStringAsync().GetAwaiter().GetResult())"
            }
            finally { $response.Dispose() }
        }
        catch { $detail = Get-LabExceptionMessage $_ }
        finally { $request.Dispose() }
        # A data role assigned minutes ago, or a new account, can answer 403 or fail briefly.
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw "Cosmos DB did not answer a read of $id as the deploying identity: $detail" }
        Write-LabLog "Cosmos DB is not ready for the deploying identity yet ($detail); retrying in 20 s."
        Start-Sleep -Seconds 20
    }
}

function Import-LabCosmosOrder {
    param(
        [Parameter(Mandatory)][System.Net.Http.HttpClient]$Client,
        [Parameter(Mandatory)][string]$Endpoint,
        [Parameter(Mandatory)][string]$CollectionUri,
        [Parameter(Mandatory)][int]$Count,
        [int]$Concurrency = 100
    )
    # Upserts orders 0 .. Count-2 in parallel batches, then the last order on its own: its presence means the
    # container is complete. Throttled requests wait for the time Cosmos DB asks for and are retried.
    $authorization = Get-LabCosmosAuthorization -Endpoint $Endpoint
    $tokenAge = [Diagnostics.Stopwatch]::StartNew()
    $queue = [System.Collections.Generic.Queue[int]]::new()
    for ($n = 0; $n -lt $Count - 1; $n++) { $queue.Enqueue($n) }
    $attempts = @{}
    $done = 0
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($queue.Count -gt 0) {
        if ($tokenAge.Elapsed.TotalMinutes -gt 20) {
            $authorization = Get-LabCosmosAuthorization -Endpoint $Endpoint
            $tokenAge.Restart()
        }
        $batch = [System.Collections.Generic.List[object]]::new()
        while ($batch.Count -lt $Concurrency -and $queue.Count -gt 0) {
            $n = $queue.Dequeue()
            $request = New-LabCosmosRequest -Method POST -Uri "$CollectionUri/docs" -Authorization $authorization `
                -PartitionKey ('cust-{0:D5}' -f (([long]$n * 7) % 20000)) -Json (New-LabCosmosOrderJson -Number $n)
            $batch.Add([pscustomobject]@{ Number = $n; Request = $request; Task = $Client.SendAsync($request) })
        }
        try { [void][System.Threading.Tasks.Task]::WaitAll([System.Threading.Tasks.Task[]]@($batch.Task)) } catch { Write-Verbose 'Failed requests are retried below.' }
        $waitMilliseconds = 0
        foreach ($item in $batch) {
            $status = 0
            $detail = ''
            if ($item.Task.IsCompletedSuccessfully) {
                $response = $item.Task.Result
                $status = [int]$response.StatusCode
                if ($status -eq 429) {
                    $values = $null
                    if ($response.Headers.TryGetValues('x-ms-retry-after-ms', [ref]$values)) {
                        $waitMilliseconds = [Math]::Max($waitMilliseconds, [int](@($values)[0]))
                    }
                }
                elseif ($status -ge 300) { $detail = $response.Content.ReadAsStringAsync().GetAwaiter().GetResult() }
                $response.Dispose()
            }
            else { $detail = Get-LabExceptionMessage $item.Task.Exception }
            $item.Request.Dispose()
            if ($status -ge 200 -and $status -lt 300) { $done++; continue }
            if ($status -in 401, 403, 400, 404, 413) {
                throw "Cosmos DB rejected an order with HTTP $status`: $detail"
            }
            $attempts[$item.Number] = 1 + [int]$attempts[$item.Number]
            if ($attempts[$item.Number] -gt 12) { throw "Cosmos DB kept failing for order $($item.Number) (HTTP $status $detail)." }
            $queue.Enqueue($item.Number)
            if ($status -ne 429) { $waitMilliseconds = [Math]::Max($waitMilliseconds, 1000 * [Math]::Min(30, [int]$attempts[$item.Number])) }
        }
        if ($waitMilliseconds -gt 0) { Start-Sleep -Milliseconds ([Math]::Min($waitMilliseconds, 30000)) }
        if ($done -gt 0 -and $done % 20000 -lt $Concurrency) {
            Write-LabLog ("Cosmos DB: {0:N0} of {1:N0} orders loaded ({2:N0}/s)." -f $done, ($Count - 1), ($done / [Math]::Max(1, $clock.Elapsed.TotalSeconds)))
        }
    }
    # The marker order goes last, after every other order is in.
    $last = $Count - 1
    $request = New-LabCosmosRequest -Method POST -Uri "$CollectionUri/docs" -Authorization $authorization `
        -PartitionKey ('cust-{0:D5}' -f (([long]$last * 7) % 20000)) -Json (New-LabCosmosOrderJson -Number $last)
    $response = $Client.SendAsync($request).GetAwaiter().GetResult()
    try {
        if ([int]$response.StatusCode -ge 300) {
            throw "Cosmos DB returned HTTP $([int]$response.StatusCode) for the last order: $($response.Content.ReadAsStringAsync().GetAwaiter().GetResult())"
        }
    }
    finally { $response.Dispose(); $request.Dispose() }
}

function Get-LabCosmosThroughput {
    param([Parameter(Mandatory)][string]$ContainerId)
    $settings = (Invoke-LabRestRequest -Audience Arm -Uri "$ContainerId/throughputSettings/default?api-version=$Lab05CosmosApiVersion").Body
    $resource = Get-LabValue (Get-LabValue $settings 'properties') 'resource'
    return [pscustomobject]@{
        Throughput = [int](Get-LabValue $resource 'throughput')
        Pending    = [string](Get-LabValue $resource 'offerReplacePending') -eq 'true'
    }
}

function Set-LabCosmosThroughput {
    param([Parameter(Mandatory)][string]$ContainerId, [Parameter(Mandatory)][int]$Throughput, [int]$TimeoutSeconds = 900)
    $current = Get-LabCosmosThroughput -ContainerId $ContainerId
    if ($current.Throughput -eq $Throughput -and -not $current.Pending) { return }
    Write-LabLog "Cosmos DB: setting '$(($ContainerId -split '/')[-1])' to $Throughput RU/s."
    Invoke-LabRestRequest -Audience Arm -Method PUT -Uri "$ContainerId/throughputSettings/default?api-version=$Lab05CosmosApiVersion" `
        -Body @{ properties = @{ resource = @{ throughput = $Throughput } } } | Out-Null
    $deadline = [DateTimeOffset]::UtcNow.AddSeconds($TimeoutSeconds)
    while ($true) {
        $current = Get-LabCosmosThroughput -ContainerId $ContainerId
        if ($current.Throughput -eq $Throughput -and -not $current.Pending) { return }
        if ([DateTimeOffset]::UtcNow -ge $deadline) { throw "Cosmos DB throughput did not reach $Throughput RU/s within $TimeoutSeconds s." }
        Start-Sleep -Seconds 10
    }
}

function Initialize-Lab05Cosmos {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][string]$AccountName,
        [Parameter(Mandatory)][string]$Endpoint,
        [Parameter(Mandatory)][string]$Database,
        [Parameter(Mandatory)][int]$RunThroughput
    )
    $handler = [System.Net.Http.SocketsHttpHandler]::new()
    $handler.MaxConnectionsPerServer = 128
    $handler.PooledConnectionLifetime = [TimeSpan]::FromMinutes(5)
    $client = [System.Net.Http.HttpClient]::new($handler)
    $client.Timeout = [TimeSpan]::FromSeconds(65)
    try {
        foreach ($container in 'orders', 'orders_tuned') {
            $containerId = "/subscriptions/$SubscriptionId/resourceGroups/$ResourceGroupName/providers/Microsoft.DocumentDB/" +
                "databaseAccounts/$AccountName/sqlDatabases/$Database/containers/$container"
            $collectionUri = "$($Endpoint.TrimEnd('/'))/dbs/$Database/colls/$container"
            $authorization = Get-LabCosmosAuthorization -Endpoint $Endpoint
            if (Test-LabCosmosOrder -Client $client -CollectionUri $collectionUri -Authorization $authorization -Number ($Lab05CosmosOrders - 1)) {
                Write-LabLog "Cosmos DB: '$container' already holds the $($Lab05CosmosOrders.ToString('N0')) orders."
                # A run that stopped while loading may have left the container at the loading throughput.
                Set-LabCosmosThroughput -ContainerId $containerId -Throughput $RunThroughput
                continue
            }
            Write-LabLog "Cosmos DB: loading $($Lab05CosmosOrders.ToString('N0')) orders into '$container' at $Lab05CosmosLoadThroughput RU/s."
            Set-LabCosmosThroughput -ContainerId $containerId -Throughput $Lab05CosmosLoadThroughput
            try {
                Import-LabCosmosOrder -Client $client -Endpoint $Endpoint -CollectionUri $collectionUri -Count $Lab05CosmosOrders
            }
            finally {
                # Billing follows provisioned throughput, so restoring it matters even when loading failed.
                Set-LabCosmosThroughput -ContainerId $containerId -Throughput $RunThroughput
            }
        }
    }
    finally {
        $client.Dispose()
    }
}

# ------------------------------------------------------------------------------------------------ Lab 05

function Initialize-Lab05Data {
    param(
        [Parameter(Mandatory)][string]$SubscriptionId,
        [Parameter(Mandatory)][string]$ResourceGroupName,
        [Parameter(Mandatory)][hashtable]$Outputs,
        [Parameter(Mandatory)][object]$Administrator,
        [AllowEmptyCollection()][object[]]$Participants = @()
    )
    # Every store is attempted even when an earlier one fails; the failures are reported together.
    $failures = [System.Collections.Generic.List[string]]::new()
    try {
        Initialize-Lab05Sql -Server ([string]$Outputs['sqlServerFqdn']) -Database ([string]$Outputs['sqlDatabaseName']) -Participants $Participants
    }
    catch { $failures.Add("Azure SQL Database: $(Get-LabExceptionMessage $_)") }
    try {
        $administratorName = if ($Administrator.Kind -eq 'User') { $Administrator.CapacityAdministrator } else {
            Get-LabPostgresAdministratorName -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName `
                -ServerName ([string]$Outputs['postgresServerName']) -ObjectId $Administrator.ObjectId
        }
        Initialize-Lab05Postgres -HostName ([string]$Outputs['postgresServerFqdn']) -Database ([string]$Outputs['postgresDatabaseName']) `
            -AdministratorName $administratorName -Participants $Participants
    }
    catch { $failures.Add("PostgreSQL: $(Get-LabExceptionMessage $_)") }
    try {
        Initialize-Lab05Cosmos -SubscriptionId $SubscriptionId -ResourceGroupName $ResourceGroupName `
            -AccountName ([string]$Outputs['cosmosAccountName']) -Endpoint ([string]$Outputs['cosmosEndpoint']) `
            -Database ([string]$Outputs['cosmosDatabaseName']) -RunThroughput ([int]$Outputs['cosmosContainerThroughput'])
    }
    catch { $failures.Add("Cosmos DB: $(Get-LabExceptionMessage $_)") }
    if ($failures.Count -gt 0) { throw ($failures -join ' | ') }
}
