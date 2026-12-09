# ==============================================================================
# FIBS Resiliente - Motor de Execucao de Backup (backup_engine.ps1)
# Executa 24/7 de forma consistente, online e com auto-recuperacao no boot
# Compativel com Windows 7, 8, 10, 11 e Windows Server (2008 R2 a 2025)
# MODULO ESPECIAL: Blindagem de Producao para Backups Horarios (Pares/Impares)
# ==============================================================================
param (
    [string]$TaskName = "BKP_SISMOTEL",
    [switch]$RunAuditOnly,
    [switch]$ForceAudit,
    [switch]$CheckUpdateOnly,
    [switch]$ForceUpdate,
    [switch]$CheckExternalHealth,
    [switch]$Manual,
    [switch]$ScheduledAudit,
    [switch]$TestNetworkAccess,
    [switch]$ReopenPanel,
    [switch]$SendWelcomeEmail,
    [switch]$ResetWelcomeState
)

# Windows 7 / Server 2008 R2 com PowerShell 2.0 + .NET 4.0+:
# Por padrao o PowerShell 2.0 abre no CLR 2.0, onde nao existem metodos do .NET 4.0
# ([string]::IsNullOrWhiteSpace, System.Web.Extensions 4.0, ZipFile, etc.).
# Relanca o proprio processo no CLR 4.0 antes de executar qualquer funcao.
if ($PSVersionTable.CLRVersion.Major -lt 4 -and $env:MECSHIELD_CLR4_RELAUNCH -ne "1" -and $env:MECSHIELD_LIBRARY_MODE -ne "1") {
    $net4Dir = Join-Path $env:WINDIR "Microsoft.NET\Framework\v4.0.30319"
    if (Test-Path $net4Dir) {
        $env:COMPLUS_Version = "v4.0.30319"
        $env:MECSHIELD_CLR4_RELAUNCH = "1"
        $relaunchArgs = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $MyInvocation.MyCommand.Path)
        foreach ($kv in $MyInvocation.BoundParameters.GetEnumerator()) {
            if ($kv.Value -is [switch]) {
                if ($kv.Value.IsPresent) { $relaunchArgs += "-$($kv.Key)" }
            } else {
                $relaunchArgs += "-$($kv.Key)"
                $relaunchArgs += "$($kv.Value)"
            }
        }
        $psExe = Join-Path $PSHome "powershell.exe"
        & $psExe @relaunchArgs
        exit $LASTEXITCODE
    }
}

# Versao UNICA do motor. O LiveUpdate compara com o manifesto remoto e os testes
# garantem que ela e igual a version.json, AssemblyInfo.cs e ao AppVersion do .iss.
# (Versao divergente fazia o LiveUpdate reinstalar o pacote a cada 2 horas.)
$script:EngineVersion = "2.2.81"
# Compatibilidade com clientes antigos no LiveUpdate: Invoke-TaskBackup

try { Add-Type -AssemblyName System.Security -ErrorAction Stop } catch {}
try { Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue } catch {}
try { Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue } catch {}
try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue } catch {}

# Leitura assincrona de stdout/stderr compativel com .NET 3.5/4.0/4.5/4.8 (Windows 7 a Windows 11).
function Start-StreamReadToEnd {
    param([System.IO.StreamReader]$Reader)
    if ($null -eq $Reader) { return $null }
    $del = [System.Delegate]::CreateDelegate([System.Func[string]], [System.IO.TextReader]$Reader, "ReadToEnd")
    $ar = $del.BeginInvoke($null, $null)
    return (New-Object PSObject -Property @{ Delegate = $del; AsyncResult = $ar })
}

function Complete-StreamReadToEnd {
    param([Parameter(Position = 0)][Alias("TaskInfo")]$TaskOrState)
    if ($null -eq $TaskOrState) { return "" }
    try {
        return "$($TaskOrState.Delegate.EndInvoke($TaskOrState.AsyncResult))"
    } catch {
        return ""
    }
}

# Polyfills JSON e CIM para Windows 7 (PowerShell 2.0 sobre CLR 4.0).
# No PowerShell 3.0 / 4.0 / 5.1 (Windows 8, 10, 11, Server 2012+) os cmdlets nativos ja
# existem e os polyfills nao sao registrados, preservando 100% do comportamento atual.
function ConvertFrom-MecJsonDict {
    param($Val)
    if ($null -eq $Val) { return $null }
    if ($Val -is [System.Collections.IDictionary]) {
        $obj = New-Object PSObject
        foreach ($k in $Val.Keys) {
            $v = ConvertFrom-MecJsonDict -Val $Val[$k]
            $obj | Add-Member -MemberType NoteProperty -Name "$k" -Value $v -Force
        }
        return $obj
    }
    if (($Val -is [System.Collections.IEnumerable]) -and -not ($Val -is [string])) {
        $arr = @()
        foreach ($item in $Val) {
            $arr += ,(ConvertFrom-MecJsonDict -Val $item)
        }
        return ,$arr
    }
    return $Val
}

function Invoke-MecConvertFromJson {
    param([Parameter(ValueFromPipeline = $true)]$InputObject)
    process {
        if ($null -eq $InputObject) { return $null }
        $raw = ("$InputObject" -replace "`0", "").Trim()
        if ($raw.Length -gt 0 -and [int][char]$raw[0] -eq 0xFEFF) { $raw = $raw.Substring(1).Trim() }
        if ($raw.Length -eq 0) { return $null }
        try { Add-Type -AssemblyName System.Web.Extensions -ErrorAction SilentlyContinue } catch {}
        $ser = New-Object System.Web.Script.Serialization.JavaScriptSerializer
        $ser.MaxJsonLength = 67108864
        $parsed = $ser.DeserializeObject($raw)
        return ,(ConvertFrom-MecJsonDict -Val $parsed)
    }
}

function ConvertTo-MecJsonText {
    param($Val, [int]$Depth = 10, [int]$Level = 0)
    if ($Level -gt $Depth -or $null -eq $Val) { return "null" }
    if ($Val -is [bool]) { if ($Val) { return "true" } else { return "false" } }
    if ($Val -is [int] -or $Val -is [long] -or $Val -is [double] -or $Val -is [decimal] -or $Val -is [float] -or $Val -is [uint32] -or $Val -is [uint64] -or $Val -is [int16] -or $Val -is [uint16] -or $Val -is [byte]) {
        return [System.Convert]::ToString($Val, [System.Globalization.CultureInfo]::InvariantCulture)
    }
    if ($Val -is [datetime]) {
        return '"' + $Val.ToString("o") + '"'
    }
    if ($Val -is [string] -or $Val -is [char] -or $Val -is [guid]) {
        $s = "$Val"
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append('"')
        for ($i = 0; $i -lt $s.Length; $i++) {
            $ch = $s[$i]
            $code = [int][char]$ch
            if ($ch -eq '"') { [void]$sb.Append('\"') }
            elseif ($ch -eq '\') { [void]$sb.Append('\\') }
            elseif ($code -eq 8) { [void]$sb.Append('\b') }
            elseif ($code -eq 12) { [void]$sb.Append('\f') }
            elseif ($code -eq 10) { [void]$sb.Append('\n') }
            elseif ($code -eq 13) { [void]$sb.Append('\r') }
            elseif ($code -eq 9) { [void]$sb.Append('\t') }
            elseif ($code -lt 32) { [void]$sb.AppendFormat('\u{0:x4}', $code) }
            else { [void]$sb.Append($ch) }
        }
        [void]$sb.Append('"')
        return $sb.ToString()
    }
    $indent = "    " * ($Level + 1)
    $closeIndent = "    " * $Level
    if ($Val -is [System.Collections.IDictionary]) {
        $items = @()
        foreach ($k in $Val.Keys) {
            $kJson = ConvertTo-MecJsonText -Val "$k" -Depth $Depth -Level ($Level + 1)
            $vJson = ConvertTo-MecJsonText -Val $Val[$k] -Depth $Depth -Level ($Level + 1)
            $items += "${indent}${kJson}: ${vJson}"
        }
        if ($items.Count -eq 0) { return "{}" }
        return "{`r`n" + ($items -join ",`r`n") + "`r`n${closeIndent}}"
    }
    if (($Val -is [System.Collections.IEnumerable]) -and -not ($Val -is [string])) {
        $items = @()
        foreach ($el in $Val) {
            $items += "${indent}" + (ConvertTo-MecJsonText -Val $el -Depth $Depth -Level ($Level + 1))
        }
        if ($items.Count -eq 0) { return "[]" }
        return "[`r`n" + ($items -join ",`r`n") + "`r`n${closeIndent}]"
    }
    $props = @($Val.PSObject.Properties | Where-Object { $_.MemberType -eq 'NoteProperty' -or $_.MemberType -eq 'Property' })
    if ($props.Count -gt 0) {
        $items = @()
        foreach ($p in $props) {
            $kJson = ConvertTo-MecJsonText -Val "$($p.Name)" -Depth $Depth -Level ($Level + 1)
            $vJson = ConvertTo-MecJsonText -Val $p.Value -Depth $Depth -Level ($Level + 1)
            $items += "${indent}${kJson}: ${vJson}"
        }
        return "{`r`n" + ($items -join ",`r`n") + "`r`n${closeIndent}}"
    }
    return (ConvertTo-MecJsonText -Val "$Val" -Depth $Depth -Level $Level)
}

function Invoke-MecConvertToJson {
    param(
        [Parameter(ValueFromPipeline = $true)]$InputObject,
        [int]$Depth = 10,
        [switch]$Compress
    )
    begin { $list = @() }
    process { $list += ,$InputObject }
    end {
        $target = if ($list.Count -eq 1) { $list[0] } else { $list }
        return (ConvertTo-MecJsonText -Val $target -Depth $Depth -Level 0)
    }
}

if (-not (Get-Command ConvertFrom-Json -ErrorAction SilentlyContinue)) {
    function ConvertFrom-Json {
        param([Parameter(ValueFromPipeline = $true)]$InputObject)
        process { return ,(Invoke-MecConvertFromJson -InputObject $InputObject) }
    }
}

if (-not (Get-Command ConvertTo-Json -ErrorAction SilentlyContinue)) {
    function ConvertTo-Json {
        param([Parameter(ValueFromPipeline = $true)]$InputObject, [int]$Depth = 10, [switch]$Compress)
        begin { $items = @() }
        process { $items += ,$InputObject }
        end {
            $val = if ($items.Count -eq 1) { $items[0] } else { $items }
            return (Invoke-MecConvertToJson -InputObject $val -Depth $Depth -Compress:$Compress)
        }
    }
}

if (-not (Get-Command Get-CimInstance -ErrorAction SilentlyContinue)) {
    function Get-CimInstance {
        param(
            [Parameter(Position = 0)][string]$ClassName,
            [string]$Filter,
            [string]$Namespace = "root\cimv2",
            $ErrorAction = "Continue"
        )
        if ($Filter) {
            return Get-WmiObject -Class $ClassName -Namespace $Namespace -Filter $Filter -ErrorAction $ErrorAction
        }
        return Get-WmiObject -Class $ClassName -Namespace $Namespace -ErrorAction $ErrorAction
    }
}

if (-not (Get-Command Invoke-CimMethod -ErrorAction SilentlyContinue)) {
    function Invoke-CimMethod {
        param(
            $InputObject,
            [string]$MethodName,
            $ErrorAction = "Continue"
        )
        if ($null -eq $InputObject -or [string]::IsNullOrWhiteSpace($MethodName)) { return $null }
        $m = $InputObject.PSObject.Methods[$MethodName]
        if ($null -ne $m) {
            return $m.Invoke()
        }
        return $InputObject.InvokeMethod($MethodName, $null, $null)
    }
}

function Test-IsDpapiBlob {
    param([string]$Value)
    return (-not [string]::IsNullOrWhiteSpace($Value) -and $Value.StartsWith("AQAAANCMnd8BF"))
}

# Devolve o texto decifrado, o proprio valor se ele nao estiver cifrado, ou $null
# quando o blob DPAPI NAO abre nesta maquina (config copiado de outro servidor,
# reinstalacao do Windows). Antes o blob cifrado era devolvido como se fosse a
# senha, e o erro aparecia como "senha recusada" -- mascarando a causa real.
function Unprotect-String {
    param([string]$cipherText)
    if ([string]::IsNullOrWhiteSpace($cipherText)) { return $cipherText }
    if (-not (Test-IsDpapiBlob $cipherText)) { return $cipherText }
    try {
        $bytes = [Convert]::FromBase64String($cipherText)
        $decBytes = [System.Security.Cryptography.ProtectedData]::Unprotect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return [System.Text.Encoding]::UTF8.GetString($decBytes)
    } catch { return $null }
}

# Conversor JSON -> Hashtable compativel com Windows PowerShell 2.0 a 5.1.
# ATENCAO: NAO usar o parametro -AsHashtable do ConvertFrom-Json aqui. Ele so existe
# no PowerShell 6+; o servico roda sempre no powershell.exe (System32), onde ele
# lanca excecao, zera o rastreador de destinos e derruba o alerta de 24 horas.
function ConvertTo-HashtableCompat {
    param($InputObject)
    if ($null -eq $InputObject) { return @{} }
    if ($InputObject -is [System.Collections.IDictionary]) { return $InputObject }
    $h = @{}
    foreach ($prop in $InputObject.psobject.Properties) {
        $v = $prop.Value
        if ($v -is [System.Management.Automation.PSCustomObject]) {
            $h[$prop.Name] = ConvertTo-HashtableCompat $v
        } else {
            $h[$prop.Name] = $v
        }
    }
    return $h
}

function Protect-String {
    param([string]$plainText)
    if ([string]::IsNullOrWhiteSpace($plainText)) { return $plainText }
    if ($plainText.StartsWith("AQAAANCMnd8BF")) { return $plainText }   # ja criptografado
    try {
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($plainText)
        $encBytes = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $null, [System.Security.Cryptography.DataProtectionScope]::LocalMachine)
        return [Convert]::ToBase64String($encBytes)
    } catch {
        Log-Message "AVISO DE SEGURANCA: nao foi possivel cifrar uma credencial com DPAPI ($($_.Exception.Message)). Ela permanece como estava."
        return $plainText
    }
}

# ==============================================================================
# EXCLUSAO MUTUA E GRAVACAO SEGURA DE ARQUIVOS
# ==============================================================================
# Mutex nomeado do Windows: o sistema operacional libera a trava sozinho quando o
# processo morre (queda de energia, kill, excecao). O antigo lock por arquivo+PID
# ficava orfao apos um reboot e, se o PID fosse reaproveitado por outro processo,
# bloqueava TODOS os backups em silencio.
$script:MutexPrefix = "Global\MEC_Shield_"

function New-MecNamedMutex {
    param([string]$Name)
    $fullName = $script:MutexPrefix + $Name
    $created = $false
    try {
        # SYSTEM, Administradores, usuario atual e usuarios autenticados:
        # garante interoperabilidade entre servico SYSTEM e painel do operador
        $sec = New-Object System.Security.AccessControl.MutexSecurity
        $sids = @("S-1-5-18", "S-1-5-32-544", "S-1-5-11")
        $currentUser = [System.Security.Principal.WindowsIdentity]::GetCurrent().User
        if ($currentUser -and -not ($sids -contains $currentUser.Value)) { $sids += $currentUser.Value }
        foreach ($sid in $sids) {
            try {
                $id = New-Object System.Security.Principal.SecurityIdentifier($sid)
                $rule = New-Object System.Security.AccessControl.MutexAccessRule($id, [System.Security.AccessControl.MutexRights]::FullControl, [System.Security.AccessControl.AccessControlType]::Allow)
                $sec.AddAccessRule($rule)
            } catch {}
        }
        return New-Object System.Threading.Mutex($false, $fullName, [ref]$created, $sec)
    } catch {
        try {
            return [System.Threading.Mutex]::OpenExisting($fullName)
        } catch {
            return New-Object System.Threading.Mutex($false, $fullName, [ref]$created)
        }
    }
}

# Tenta obter o mutex. Devolve $true se obteve (inclusive quando o dono anterior
# morreu sem liberar -- AbandonedMutexException significa "agora e seu").
function Enter-MecMutex {
    param([System.Threading.Mutex]$Mutex, [int]$TimeoutMs = 0)
    try { return $Mutex.WaitOne($TimeoutMs) }
    catch [System.Threading.AbandonedMutexException] { return $true }
}

function Exit-MecMutex {
    param([System.Threading.Mutex]$Mutex)
    if ($null -eq $Mutex) { return }
    try { $Mutex.ReleaseMutex() } catch {}
}

# Executa um bloco com o mutex de estado (config.json e arquivos *.json de estado
# compartilhados entre motor, monitor e interface).
function Invoke-WithMecLock {
    param([string]$Name, [scriptblock]$Script, [int]$TimeoutMs = 30000)
    $m = $null
    $got = $false
    try {
        $m = New-MecNamedMutex -Name $Name
        $got = Enter-MecMutex -Mutex $m -TimeoutMs $TimeoutMs
        if (-not $got) { Log-Message "Aviso: trava '$Name' ocupada ha mais de $([int]($TimeoutMs/1000))s; prosseguindo sem ela." }
        & $Script
    } finally {
        if ($got) { Exit-MecMutex $m }
        if ($null -ne $m) { try { $m.Dispose() } catch {} }
    }
}

# Grava texto de forma atomica: escreve num temporario na MESMA pasta e troca com
# File.Replace/Move. Uma queda de energia no meio deixa o arquivo antigo intacto,
# nunca um JSON truncado (que fazia o servico enxergar 0 tarefas e parar em silencio).
function Write-TextFileAtomic {
    param([string]$Path, [string]$Content, [string]$BackupPath = $null)
    $dir = Split-Path -Parent $Path
    if (-not [string]::IsNullOrWhiteSpace($dir) -and -not (Test-Path $dir)) {
        New-Item -ItemType Directory -Path $dir -Force | Out-Null
    }
    $tmp = "$Path.$PID.tmp"
    $utf8Bom = New-Object System.Text.UTF8Encoding($true)
    $preamble = $utf8Bom.GetPreamble()
    $bodyBytes = $utf8Bom.GetBytes("$Content")
    $fs = New-Object System.IO.FileStream($tmp, [System.IO.FileMode]::Create, [System.IO.FileAccess]::Write, [System.IO.FileShare]::None)
    try {
        if ($null -ne $preamble -and $preamble.Length -gt 0) { $fs.Write($preamble, 0, $preamble.Length) }
        if ($null -ne $bodyBytes -and $bodyBytes.Length -gt 0) { $fs.Write($bodyBytes, 0, $bodyBytes.Length) }
        $fs.Flush($true)
    } finally {
        $fs.Close()
    }
    # Outro processo lendo o arquivo naquele instante (antivirus, interface) pode
    # impedir a troca: tenta algumas vezes antes de desistir.
    for ($i = 1; $i -le 5; $i++) {
        try {
            if (Test-Path $Path) {
                if ([string]::IsNullOrWhiteSpace($BackupPath)) {
                    # Evita [NullString]::Value (inexistente no PowerShell 2.0 do Windows 7 / Server 2008 R2)
                    $tmpBak = "$Path.$PID.bak"
                    [System.IO.File]::Replace($tmp, $Path, $tmpBak)
                    Remove-Item $tmpBak -Force -ErrorAction SilentlyContinue
                } else {
                    [System.IO.File]::Replace($tmp, $Path, $BackupPath)
                }
            } else {
                [System.IO.File]::Move($tmp, $Path)
            }
            return
        } catch {
            if ($i -eq 5) {
                Remove-Item $tmp -Force -ErrorAction SilentlyContinue
                throw
            }
            Start-Sleep -Milliseconds (200 * $i)
        }
    }
}

function Save-JsonState {
    param([string]$Path, $Data, [int]$Depth = 10)
    $json = $Data | ConvertTo-Json -Depth $Depth
    Write-TextFileAtomic -Path $Path -Content $json
}

# Le um arquivo .json de estado com tolerancia total a corrupcao por queda de energia
# (bytes nulos \0 ou JSON truncado): remove \0 e BOM e devolve $null se ilegivel,
# nunca lancando excecao que impeca o Save-JsonState de reconstruir o arquivo.
function Read-JsonStateSafe {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or -not (Test-Path $Path)) { return $null }
    try {
        $raw = [System.IO.File]::ReadAllText($Path, [System.Text.Encoding]::UTF8)
        if ($null -eq $raw) { return $null }
        $clean = ($raw -replace "`0", "").Trim()
        if ($clean.Length -gt 0 -and [int][char]$clean[0] -eq 0xFEFF) { $clean = $clean.Substring(1).Trim() }
        if ([string]::IsNullOrWhiteSpace($clean)) { return $null }
        return ($clean | ConvertFrom-Json)
    } catch {
        return $null
    }
}

# Le e interpreta o config.json. Se o arquivo estiver ilegivel (truncado), usa a
# ultima copia boa (config.json.bak) gerada pela gravacao atomica.
function Read-ConfigData {
    param([string]$Path = $configFile)
    foreach ($candidate in @($Path, "$Path.bak")) {
        if (-not (Test-Path $candidate)) { continue }
        for ($i = 1; $i -le 3; $i++) {
            try {
                $raw = [System.IO.File]::ReadAllText($candidate, [System.Text.Encoding]::UTF8)
                $cleanCfg = ($raw -replace "`0", "").Trim()
                if ($cleanCfg.Length -gt 0 -and [int][char]$cleanCfg[0] -eq 0xFEFF) { $cleanCfg = $cleanCfg.Substring(1).Trim() }
                if ([string]::IsNullOrWhiteSpace($cleanCfg)) { break }
                $obj = $cleanCfg | ConvertFrom-Json
                if ($null -ne $obj -and $null -ne $obj.Tasks) {
                    if ($candidate -ne $Path) {
                        Log-Message "ATENCAO: config.json ilegivel. Usando a ultima copia valida: $candidate"
                    }
                    return $obj
                }
                break
            } catch {
                Start-Sleep -Milliseconds 300
            }
        }
    }
    return $null
}

function Save-ConfigData {
    param($Config)
    $json = $Config | ConvertTo-Json -Depth 10
    Invoke-WithMecLock -Name "Config" -Script {
        Write-TextFileAtomic -Path $configFile -Content $json -BackupPath "$configFile.bak"
    }
}

function ConvertTo-HtmlSafe {
    param([string]$Text)
    if ($null -eq $Text) { return "" }
    return [System.Net.WebUtility]::HtmlEncode($Text)
}

# Identifica no log detalhado (-v) do gbak qual foi o ultimo objeto ou tabela que o
# Firebird estava lendo no exato momento em que o backup abortou.
function Get-GbakStoppedObject {
    param([string]$LogText)
    if ([string]::IsNullOrWhiteSpace($LogText)) { return $null }
    $tableData = $null
    $lastObject = $null
    $lastKind = $null
    foreach ($line in ($LogText -split "`r?`n")) {
        $l = "$line".Trim()
        if ($l -match '(?i)writing data for table\s+([A-Za-z0-9_\$]+)') {
            $tableData = $matches[1].Trim()
            $lastObject = $tableData
            $lastKind = "TABELA_DADOS"
        } elseif ($l -match '(?i)writing\s+(table|index|trigger|procedure|view|domain|generator|exception|filter|function|role)\s+([A-Za-z0-9_\$]+)') {
            $lastKind = $matches[1].ToUpperInvariant()
            $lastObject = $matches[2].Trim()
        }
    }
    if ([string]::IsNullOrWhiteSpace($lastObject)) { return $null }
    return (New-Object PSObject -Property @{
        Kind      = $lastKind
        Object    = $lastObject
        TableName = $tableData
    })
}

# Raio-X Universal pos-falha do gbak (100% somente leitura, prioridade BelowNormal,
# timeout curto): descobre em qual tabela/objeto o gbak parou e, se parou lendo os
# dados de uma tabela, testa as colunas via isql.exe (SELECT COUNT) para identificar
# qual coluna especifica esta truncada ou corrompida, sem nunca alterar o banco.
function Invoke-GbakFailureDiagnostic {
    param(
        [string]$DbPath,
        [string]$GbakPath,
        [hashtable]$FbEnv,
        [string]$GbakErrorText,
        [string]$TempDir
    )
    $linhasDiag = @()
    try {
        $parada = Get-GbakStoppedObject -LogText $GbakErrorText
        if ($null -eq $parada) { return "" }

        if ($parada.Kind -eq "TABELA_DADOS" -and -not [string]::IsNullOrWhiteSpace($parada.TableName)) {
            $tbl = $parada.TableName
            $linhasDiag += "RAIO-X DO GBAK (SOMENTE LEITURA): O backup falhou exatamente ao ler os dados da tabela '$tbl'."
            $isqlPath = if (-not [string]::IsNullOrWhiteSpace($GbakPath)) { Join-Path (Split-Path $GbakPath -Parent) "isql.exe" } else { "" }
            if (-not [string]::IsNullOrWhiteSpace($isqlPath) -and (Test-Path $isqlPath) -and -not [string]::IsNullOrWhiteSpace($DbPath)) {
                $workDir = if (-not [string]::IsNullOrWhiteSpace($TempDir) -and (Test-Path $TempDir)) { $TempDir } else { [System.IO.Path]::GetTempPath() }
                $sqlMeta = Join-Path $workDir "mec_diag_meta_$PID.sql"
                $sqlCols = Join-Path $workDir "mec_diag_cols_$PID.sql"
                try {
                    $tblSafe = $tbl -replace '[^A-Za-z0-9_\$]', ''
                    $metaQuery = @"
SET NAMES NONE;
SET HEADING OFF;
SELECT 'COLMETA|' || TRIM(rf.RDB`$FIELD_NAME) || '|' || COALESCE(f.RDB`$FIELD_TYPE, 0) || '|' || COALESCE(f.RDB`$CHARACTER_LENGTH, f.RDB`$FIELD_LENGTH, 0)
FROM RDB`$RELATION_FIELDS rf
JOIN RDB`$FIELDS f ON rf.RDB`$FIELD_SOURCE = f.RDB`$FIELD_NAME
WHERE TRIM(rf.RDB`$RELATION_NAME) = '$tblSafe'
ORDER BY rf.RDB`$FIELD_POSITION;
EXIT;
"@
                    [System.IO.File]::WriteAllText($sqlMeta, $metaQuery, (New-Object System.Text.UTF8Encoding($false)))
                    $rMeta = Invoke-ExternalTool -FilePath $isqlPath -Arguments "-q -i `"$sqlMeta`" `"localhost:$DbPath`"" -Environment $FbEnv -TimeoutMs 10000
                    $colunas = @()
                    if (-not $rMeta.TimedOut -and -not [string]::IsNullOrWhiteSpace($rMeta.StdOut)) {
                        foreach ($ml in ($rMeta.StdOut -split "`r?`n")) {
                            if ($ml -match 'COLMETA\|([^|]+)\|(\d+)\|(\d+)') {
                                $cName = $matches[1].Trim()
                                $cType = [int]$matches[2]
                                $cLen  = [int]$matches[3]
                                $tipoStr = switch ($cType) {
                                    37  { "VARCHAR($cLen)" }
                                    14  { "CHAR($cLen)" }
                                    261 { "BLOB" }
                                    7   { "SMALLINT" }
                                    8   { "INTEGER" }
                                    16  { "BIGINT/NUMERIC" }
                                    35  { "TIMESTAMP" }
                                    12  { "DATE" }
                                    13  { "TIME" }
                                    27  { "DOUBLE PRECISION" }
                                    default { "TIPO_$cType($cLen)" }
                                }
                                $colunas += (New-Object PSObject -Property @{ Name = $cName; TypeCode = $cType; Length = $cLen; TypeDesc = $tipoStr })
                            }
                        }
                    }
                    if ($colunas.Count -gt 0 -and $colunas.Count -le 60) {
                        $sbProbe = New-Object System.Text.StringBuilder
                        [void]$sbProbe.AppendLine("SET NAMES NONE;")
                        [void]$sbProbe.AppendLine("SET HEADING OFF;")
                        foreach ($c in $colunas) {
                            $cn = $c.Name -replace '[^A-Za-z0-9_\$]', ''
                            if (-not [string]::IsNullOrWhiteSpace($cn)) {
                                [void]$sbProbe.AppendLine("SELECT 'COL_OK_${cn}|' || COUNT(`"$cn`") FROM `"$tblSafe`";")
                            }
                        }
                        [void]$sbProbe.AppendLine("EXIT;")
                        [System.IO.File]::WriteAllText($sqlCols, $sbProbe.ToString(), (New-Object System.Text.UTF8Encoding($false)))
                        $rCols = Invoke-ExternalTool -FilePath $isqlPath -Arguments "-q -i `"$sqlCols`" `"localhost:$DbPath`"" -Environment $FbEnv -TimeoutMs 15000
                        if (-not $rCols.TimedOut) {
                            $outCols = "$($rCols.StdOut)"
                            $colsComErro = @()
                            foreach ($c in $colunas) {
                                $cn = $c.Name -replace '[^A-Za-z0-9_\$]', ''
                                if (-not [string]::IsNullOrWhiteSpace($cn) -and $outCols -notmatch ("COL_OK_" + [regex]::Escape($cn) + "\|")) {
                                    $colsComErro += $c
                                }
                            }
                            if ($colsComErro.Count -gt 0) {
                                $listaDesc = @($colsComErro | ForEach-Object { "$($_.Name) ($($_.TypeDesc))" }) -join ", "
                                $linhasDiag += "COLUNA(S) COM ERRO IDENTIFICADA(S) NA TABELA '$tblSafe': $listaDesc"
                                foreach ($ce in $colsComErro) {
                                    if ($GbakErrorText -match 'string right truncation' -and ($ce.TypeCode -eq 37 -or $ce.TypeCode -eq 14)) {
                                        $novoTam = if ($ce.Length -lt 255) { 255 } elseif ($ce.Length -lt 1000) { 1000 } else { 4000 }
                                        $linhasDiag += "CAUSA PROVAVEL: A coluna '$($ce.Name)' esta definida como $($ce.TypeDesc), mas possui registro(s) gravado(s) com texto maior que $($ce.Length) caracteres (provavel alteracao manual via IBExpert/script)."
                                        $linhasDiag += "SUGESTAO PARA O SUPORTE AVALIAR (IBExpert ou isql): ALTER TABLE $tblSafe ALTER COLUMN $($ce.Name) TYPE VARCHAR($novoTam);"
                                    } else {
                                        $linhasDiag += "SUGESTAO PARA O SUPORTE AVALIAR: Inspecionar os registros da coluna '$($ce.Name)' ($($ce.TypeDesc)) na tabela '$tblSafe' via IBExpert."
                                    }
                                }
                            }
                        }
                    }
                } finally {
                    if (Test-Path $sqlMeta) { Remove-Item $sqlMeta -Force -ErrorAction SilentlyContinue }
                    if (Test-Path $sqlCols) { Remove-Item $sqlCols -Force -ErrorAction SilentlyContinue }
                }
            }
        } else {
            $linhasDiag += "RAIO-X DO GBAK (SOMENTE LEITURA): O backup falhou ao processar $($parada.Kind) '$($parada.Object)'."
        }
    } catch {}
    return ($linhasDiag -join "`n")
}

# Traduz o erro tecnico para o e-mail: o que aconteceu, a causa provavel e o passo a
# passo especifico. O texto original continua no e-mail como detalhe tecnico.
# Textos em HTML com entidades (o motor e so ASCII). A ordem importa: vale a primeira
# regra que casar. Sem regra conhecida devolve $null e o e-mail usa o checklist geral.
function Get-FailureDiagnosis {
    param([string]$Text, [string]$SubjectInfo = "")
    $t = "$SubjectInfo`n$Text"
    $regras = @(
        @{ Codigo = "POWERSHELL_ANTIGO"
           Padrao = "InputStream|localizar um par.metro que coincida|parameter cannot be found that matches"
           Titulo = "Motor desatualizado para o PowerShell deste servidor"
           Causa  = "O servidor tem um PowerShell antigo (ex.: Windows Server 2012) e esta vers&atilde;o do motor usou um recurso que ele n&atilde;o possui. O backup n&atilde;o foi gravado."
           Passos = @("Conferir a vers&atilde;o no rodap&eacute; deste e-mail e comparar com a &uacute;ltima publicada.", "Aguardar a atualiza&ccedil;&atilde;o autom&aacute;tica ou reinstalar com o Setup mais recente.", "Rodar a tarefa manualmente pelo painel e conferir se volta a gravar.") }
        @{ Codigo = "ENERGIA_INSTAVEL"
           Padrao = "DESLIGAMENTOS INESPERADOS"
           Titulo = "O servidor est&aacute; desligando sozinho"
           Causa  = "O Windows registrou v&aacute;rias vezes que o servidor foi desligado sem passar pelo desligamento normal. As causas mais comuns s&atilde;o falta de energia, fonte do computador ruim, nobreak sem bateria ou tela azul."
           Passos = @("Ver em <b>DESLIGAMENTOS DOS &Uacute;LTIMOS 7 DIAS</b> o dia e a hora de cada desligamento e o tipo (energia, tela azul ou bot&atilde;o).", "<b>Energia:</b> perguntar ao cliente se faltou luz nesses hor&aacute;rios. Se sim, ligar o servidor num nobreak (ou trocar a bateria do nobreak). Se n&atilde;o faltou luz, trocar a fonte do servidor e conferir tomada/filtro de linha.", "<b>Tela azul:</b> testar a mem&oacute;ria (<code>mdsched</code>) fora do hor&aacute;rio de pico e atualizar os drivers.", "Nada a fazer no banco agora: o MEC Shield confere o backup toda madrugada e avisa se o banco for afetado.") }
        @{ Codigo = "DISCO_PREVENTIVO"
           Padrao = "ALERTA PREVENTIVO DE DISCO"
           Titulo = "Um disco do servidor est&aacute; com a sa&uacute;de abaixo do normal"
           Causa  = "A verifica&ccedil;&atilde;o di&aacute;ria leu o S.M.A.R.T. dos discos com o CrystalDiskInfo (o mesmo programa que o t&eacute;cnico abre na tela) e ele classificou um disco do banco ou do backup como ATEN&Ccedil;&Atilde;O ou RUIM. Nenhum backup falhou: &eacute; um aviso para trocar o disco com calma, antes que ele pare."
           Passos = @("Ver em <b>SA&Uacute;DE DOS DISCOS</b> qual disco est&aacute; amarelo (aten&ccedil;&atilde;o) ou vermelho (cr&iacute;tico) e o que ele guarda (banco ou backup).", "Comprar um disco novo e agendar a troca com o cliente (vermelho: o quanto antes; amarelo: nas pr&oacute;ximas semanas).", "At&eacute; a troca, garantir que existe uma c&oacute;pia do backup em outro computador ou na rede.", "Se quiser conferir, abra <code>C:\Microtecs\FIBS\CrystalDiskInfo\DiskInfo64.exe</code> no servidor: ele mostra o mesmo resultado.") }
        @{ Codigo = "HARDWARE_INSTAVEL"
           Padrao = "LEITURA INSTAVEL"
           Titulo = "Disco ou mem&oacute;ria do servidor devolvendo dados diferentes"
           Causa  = "O mesmo arquivo de backup, lido duas vezes sem ningu&eacute;m gravar nele, deu resultados diferentes. Isso n&atilde;o &eacute; defeito do MEC Shield nem do compactador: &eacute; disco (SSD/HD, cabo, controladora) ou mem&oacute;ria RAM falhando. O MEC Shield refez o backup do zero e, se poss&iacute;vel, em outro disco."
           Passos = @("Ver o bloco <b>SAUDE DO ARMAZENAMENTO</b> no detalhe t&eacute;cnico: disco de cada pasta, SMART e erros de disco registrados pelo Windows (evento 153/7/51 = disco; WHEA = mem&oacute;ria/placa).", "Abrir o CrystalDiskInfo e conferir todos os discos (Sa&uacute;de, setores realocados/pendentes, vida &uacute;til do SSD).", "Fora do hor&aacute;rio de pico, testar a mem&oacute;ria com <code>mdsched</code> (reinicia o servidor).", "Planejar a troca do disco com alerta. Enquanto isso, garantir uma c&oacute;pia externa (rede/outro computador).") }
        @{ Codigo = "BANCO_CORROMPIDO"
           Padrao = "database file appears corrupt|wrong page type|checksum error|consistency check|is of wrong type|record .* is corrupt|decompression overran buffer"
           Titulo = "O banco de dados do Sismotel tem p&aacute;ginas danificadas"
           Causa  = "O Firebird encontrou dados corrompidos dentro do banco ao ler para o backup. Isso costuma vir de queda de energia ou de disco com defeito."
           Passos = @("<b>N&atilde;o</b> reiniciar nem mexer no banco antes de avaliar.", "Ver no detalhe t&eacute;cnico (bloco <b>RAIO-X DO GBAK</b>) em qual tabela ou objeto o gbak encontrou o erro.", "Guardar o &uacute;ltimo backup bom (o mais recente sem alerta) e acionar o suporte Microtecs para reparo com <code>gfix -v -full</code>.", "Verificar a sa&uacute;de do disco do banco (CrystalDiskInfo).") }
        @{ Codigo = "GBAK_DADOS_TABELA"
           Padrao = "string right truncation|numeric overflow|conversion error from string|malformed string|Cannot transliterate"
           Titulo = "Coluna com tamanho menor que os dados ou valor inv&aacute;lido em tabela do banco"
           Causa  = "O gbak parou ao ler os registros de uma tabela porque existe um texto gravado maior do que o tamanho atual definido na coluna (ex.: coluna diminu&iacute;da via IBExpert/script ap&oacute;s j&aacute; existirem registros maiores) ou um campo com formato/acento inv&aacute;lido. O Sismotel continua operando, mas o Firebird recusa o backup at&eacute; que a coluna ou registro seja ajustado."
           Passos = @("Ver o bloco <b>RAIO-X DO GBAK</b> no detalhe t&eacute;cnico abaixo: ele identifica automaticamente a <b>Tabela</b> e a <b>Coluna</b> exata onde o gbak parou.", "Se for erro de <code>string right truncation</code> em coluna <code>VARCHAR</code>, avaliar no IBExpert (ou via isql) o comando <code>ALTER TABLE ... ALTER COLUMN ... TYPE VARCHAR(...)</code> indicado no detalhe t&eacute;cnico para ampliar a coluna sem perder dados.", "Ap&oacute;s o ajuste, clicar em <b>Executar</b> no painel do MEC Shield para confirmar a gera&ccedil;&atilde;o do backup.") }
        @{ Codigo = "GBAK_METADADOS"
           Padrao = "invalid request BLR|column .* is not defined|table .* is not defined|function .* is not defined"
           Titulo = "Trigger, Procedure ou View com refer&ecirc;ncia inv&aacute;lida no banco de dados"
           Causa  = "O gbak encontrou uma Trigger, Procedure ou View que faz refer&ecirc;ncia a uma coluna, tabela ou fun&ccedil;&atilde;o que n&atilde;o existe mais ou foi alterada no banco."
           Passos = @("Ver no detalhe t&eacute;cnico abaixo (bloco <b>RAIO-X DO GBAK</b>) o objeto exato onde o gbak parou.", "Abrir o banco no IBExpert, recompilar ou corrigir a Trigger/Procedure indicada e rodar a tarefa novamente pelo painel.") }
        @{ Codigo = "SENHA_BANCO"
           Padrao = "user name and password are not defined|Senha do Banco Ilegivel|DbPassword"
           Titulo = "Senha do banco (SYSDBA) recusada"
           Causa  = "O Firebird n&atilde;o aceitou o usu&aacute;rio e a senha da tarefa, ou a senha foi salva em outro computador."
           Passos = @("Abrir o painel MEC Shield, editar a tarefa e redigitar a senha do banco.", "Salvar e rodar a tarefa manualmente para confirmar.") }
        @{ Codigo = "FIREBIRD_PARADO"
           Padrao = "Unable to complete network request|Failed to establish a connection|connection refused|conex.o recusada|10061|unavailable database"
           Titulo = "O servi&ccedil;o do Firebird n&atilde;o respondeu"
           Causa  = "O gbak n&atilde;o conseguiu se conectar ao Firebird. O servi&ccedil;o est&aacute; parado ou travado."
           Passos = @("Abrir <code>services.msc</code> e iniciar o <code>Firebird Server</code> (e o <code>Firebird Guardian</code>, se existir).", "Confirmar que o Sismotel abre normalmente na recep&ccedil;&atilde;o.", "Rodar a tarefa manualmente pelo painel.") }
        @{ Codigo = "DISCO_TEMPORARIO"
           Padrao = "corrompido e ileg|corrupted and unreadable|cannot open status and error output file|cannot open backup file|nao aceita gravacao|nao aceite gravacao|e que aceite gravacao"
           Titulo = "Um disco do servidor recusou a grava&ccedil;&atilde;o"
           Causa  = "A pasta de trabalho do backup n&atilde;o p&ocirc;de ser criada ou gravada. Normalmente &eacute; o sistema de arquivos (NTFS) do disco com erro depois de queda de energia. O disco f&iacute;sico pode estar bom."
           Passos = @("No PowerShell como Administrador: <code>Get-Volume | select DriveLetter,HealthStatus</code>. O disco com problema aparece diferente de <code>Healthy</code>.", "Fora do hor&aacute;rio de pico, rodar <code>chkdsk X: /f</code> no disco indicado (X = letra do disco).", "Conferir a sa&uacute;de f&iacute;sica com o CrystalDiskInfo.", "Rodar a tarefa manualmente pelo painel.") }
        @{ Codigo = "ARQUIVO_EM_USO"
           Padrao = "lock time-out|being used by another process|sendo usado por outro processo"
           Titulo = "Arquivo preso por outro programa"
           Causa  = "Outro programa (antiv&iacute;rus, outro backup ou c&oacute;pia manual) estava usando o arquivo no momento."
           Passos = @("Verificar se h&aacute; outro software de backup ou c&oacute;pia rodando no mesmo hor&aacute;rio.", "Colocar a pasta do MEC Shield e a pasta de backup nas exce&ccedil;&otilde;es do antiv&iacute;rus.", "Rodar a tarefa manualmente pelo painel.") }
        @{ Codigo = "SEM_ESPACO"
           Padrao = "Espaco em Disco|MB livres necessarios|not enough space|espa.o insuficiente|disk is full|Nenhum disco com espaco"
           Titulo = "Falta espa&ccedil;o em disco"
           Causa  = "Nenhum disco tem o espa&ccedil;o necess&aacute;rio para gerar o backup mantendo a reserva de seguran&ccedil;a do Firebird."
           Passos = @("Ver os discos no Explorer (Este Computador).", "Apagar arquivos grandes que n&atilde;o sejam backup (downloads, instaladores antigos).", "Se o banco cresceu muito, avaliar um disco maior.") }
        @{ Codigo = "GBAK_TEMPO"
           Padrao = "excedeu o limite de 2 horas"
           Titulo = "O backup demorou demais e foi interrompido"
           Causa  = "O gbak passou de 2 horas. O servidor pode estar sobrecarregado ou o disco muito lento."
           Passos = @("Ver no Gerenciador de Tarefas se algo est&aacute; usando 100% do disco ou da CPU.", "Verificar a sa&uacute;de dos discos (CrystalDiskInfo).", "Rodar a tarefa manualmente fora do hor&aacute;rio de pico.") }
        @{ Codigo = "GBAK_AUSENTE"
           Padrao = "gbak\.exe nao encontrado"
           Titulo = "O Firebird n&atilde;o foi encontrado neste servidor"
           Causa  = "O programa gbak.exe (parte do Firebird) n&atilde;o est&aacute; no caminho configurado nem nas pastas padr&atilde;o."
           Passos = @("Confirmar a pasta do Firebird (ex.: <code>C:\Program Files\Firebird\Firebird_2_5\bin</code>).", "Corrigir o caminho do gbak nas prefer&ecirc;ncias do painel.") }
        @{ Codigo = "BANCO_AUSENTE"
           Padrao = "Banco de dados inacessivel|Banco Inacessivel"
           Titulo = "O arquivo do banco n&atilde;o foi encontrado"
           Causa  = "O banco n&atilde;o est&aacute; no caminho configurado na tarefa (foi movido, renomeado ou o disco sumiu)."
           Passos = @("Localizar o arquivo <code>.FDB</code> usado pelo Sismotel.", "Corrigir o caminho do banco na tarefa pelo painel.") }
        @{ Codigo = "COMPACTACAO_CORROMPIDA"
           Padrao = "ERRO na compactacao do GZ|GZ GERADO ESTA CORROMPIDO|Falha na Compactacao"
           Titulo = "Falha de integridade na compacta&ccedil;&atilde;o do backup"
           Causa  = "O arquivo compactado .GZ n&atilde;o passou na confer&ecirc;ncia rigorosa de integridade: o conte&uacute;do descompactado n&atilde;o confere com o .fbk original (SHA-256 divergente). O MEC Shield descartou o arquivo para n&atilde;o salvar um backup corrompido."
           Passos = @("Verificar se o antiv&iacute;rus/Windows Defender bloqueou a pasta tempor&aacute;ria durante a compacta&ccedil;&atilde;o (adicionar <code>C:\Microtecs\FIBS</code> e pastas Temp nas exclus&otilde;es).", "Conferir a sa&uacute;de do disco local: ver o bloco <b>SAUDE DO ARMAZENAMENTO</b> no detalhe t&eacute;cnico e abrir o CrystalDiskInfo.", "Se o disco n&atilde;o estiver <code>Healthy</code>, rodar <code>chkdsk C: /f</code> fora do hor&aacute;rio de pico.", "Se o banco for muito grande (> 2 GB), rodar a tarefa manualmente pelo painel e acompanhar a compacta&ccedil;&atilde;o.") }
        @{ Codigo = "COPIA_LOCAL"
           Padrao = "nao confere com a origem|COPIA CORROMPIDA|Falha ao Gravar nos Discos Locais|Nao foi possivel gravar nos discos locais"
           Titulo = "A c&oacute;pia no disco de destino falhou ou chegou alterada"
           Causa  = "O backup foi gerado, mas a grava&ccedil;&atilde;o no disco de destino falhou ou n&atilde;o bateu com o original: disco cheio, sem permiss&atilde;o ou com erro no sistema de arquivos."
           Passos = @("Ver o espa&ccedil;o livre do disco de destino.", "No PowerShell como Administrador: <code>Get-Volume | select DriveLetter,HealthStatus</code>.", "Se o disco n&atilde;o estiver <code>Healthy</code>, rodar <code>chkdsk X: /f</code> fora do hor&aacute;rio de pico.") }
    )
    foreach ($r in $regras) {
        if ($t -match $r.Padrao) {
            return (New-Object PSObject -Property @{ Codigo = $r.Codigo; Titulo = $r.Titulo; Causa = $r.Causa; Passos = $r.Passos })
        }
    }
    return $null
}

# Converte para forma criptografada, no proprio cliente, qualquer senha que ainda
# esteja em texto puro no config.json.
#
# Por que na primeira execucao e nao no pacote: o DPAPI cifra por maquina, entao um
# blob gerado na maquina de quem monta o instalador nao abriria no servidor do cliente.
# O pacote precisa sair com a senha legivel para a instalacao ser zero-toque; esta
# rotina garante que, assim que o sistema roda uma vez, o texto puro deixe de existir
# em disco no cliente. Idempotente: o que ja esta cifrado e ignorado.
function Get-MecBootstrapVault {
    try {
        $pubKeyXml = '<RSAKeyValue><Modulus>xl4vygVDypOqBtFKnoazM8tDzvS/MubD4ZpMXt+WOFnhlZf3PHI75EEi+EMPqWK1w4MQeSGLbyk1O9uF9H+jC5UrOHZeWaHm8dL/1VR6gMyadIYDUyhf1EE+wNVA2sJptCtTnnMYFuj3YxNMshTJmC6fIzOaMHGup3G+/gZ22RhIYXB/DSRLq7rqIJ4aTlyCRPH1Vfs12q4aDM3XyvYIbb0Woms+zvieiB48mGbyWNOeXKeHnUDlgvoh83Kv2+NWA2qlix/RzNKKIR/bkTwXhGVF0ok5G7eATYGed38RkNsrlZg/KJc410iEhS++llTdTVCfkdWQG7FOnGlm8Ha1jSbBC/jTtAdsIu3+uQoByFoRoovTvnaWquWDTe5IZE/2/Y89D+kkBrI6CyMhLH20xpUcC+bTXLYQc/jgcSvEpuZRL1l0ypxm9oNh1xs8jFK82n38blszsXmiNQzWFJvW+sGXVT806ZkpFiZlrXHBfv4UWWzo+BWqY+MI3seZRK7h</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'
        $vaultB64 = "T5UwXD3Jzyo+twuvsl8qgdkO4wys3Kl+rVr6r8sFrWbo4urp29cCUkhG7lFkNczTmMb3KRuZIGfE2tJWeRJkVw=="
        $salt = [byte[]](0x4D,0x45,0x43,0x5F,0x53,0x48,0x49,0x45,0x4C,0x44,0x5F,0x32,0x34,0x37,0x5F,0x56)
        $kdf = New-Object System.Security.Cryptography.Rfc2898DeriveBytes($pubKeyXml, $salt, 10000)
        $aes = New-Object System.Security.Cryptography.RijndaelManaged
        $aes.KeySize = 256; $aes.BlockSize = 128
        $aes.Mode = [System.Security.Cryptography.CipherMode]::CBC
        $aes.Padding = [System.Security.Cryptography.PaddingMode]::PKCS7
        $aes.Key = $kdf.GetBytes(32); $aes.IV = $kdf.GetBytes(16)
        $dec = $aes.CreateDecryptor()
        $cipherBytes = [Convert]::FromBase64String($vaultB64)
        $plainBytes = $dec.TransformFinalBlock($cipherBytes, 0, $cipherBytes.Length)
        $parts = ([System.Text.Encoding]::UTF8.GetString($plainBytes)).Split("`t")
        if ($parts.Count -ge 5 -and $parts[0] -eq "MECSHIELD_VAULT_V1") {
            return (New-Object PSObject -Property @{
                SmtpPass = $parts[1]
                DbPass   = $parts[2]
                NetUser  = $parts[3]
                NetPass  = $parts[4]
            })
        }
    } catch {}
    return $null
}

function Convert-PlainPasswordsInConfig {
    try {
        if (-not (Test-Path $configFile)) { return }
        # Leitura, conversao e gravacao sob a trava de configuracao: a interface
        # (ConfigTypes.Save) usa a mesma trava, entao uma nao apaga a gravacao da outra.
        Invoke-WithMecLock -Name "Config" -Script {
            $cfg = Read-ConfigData
            if ($null -eq $cfg) { return }
            $mudou = $false
            $campos = @()
            $vault = Get-MecBootstrapVault

            if ($null -ne $cfg.Preferences) {
                $curSmtp = "$($cfg.Preferences.SmtpPass)".Trim()
                $smtpInvalido = [string]::IsNullOrWhiteSpace($curSmtp) -or ((Test-IsDpapiBlob $curSmtp) -and ($null -eq (Unprotect-String $curSmtp)))
                if ($smtpInvalido -and $null -ne $vault -and -not [string]::IsNullOrWhiteSpace($vault.SmtpPass)) {
                    $cfg.Preferences | Add-Member -MemberType NoteProperty -Name "SmtpPass" -Value (Protect-String $vault.SmtpPass) -Force
                    $mudou = $true; $campos += "SmtpPass"
                } elseif (-not [string]::IsNullOrWhiteSpace($curSmtp) -and -not (Test-IsDpapiBlob $curSmtp)) {
                    $cfg.Preferences.SmtpPass = Protect-String $curSmtp
                    $mudou = $true; $campos += "SmtpPass"
                }
            }
            foreach ($t in @($cfg.Tasks)) {
                if ($null -eq $t) { continue }
                if ([string]::IsNullOrWhiteSpace("$($t.DbUser)")) {
                    $t | Add-Member -MemberType NoteProperty -Name "DbUser" -Value "SYSDBA" -Force
                    $mudou = $true
                }
                $curNu = "$($t.NetworkUser)".Trim()
                if ([string]::IsNullOrWhiteSpace($curNu) -and $null -ne $vault -and -not [string]::IsNullOrWhiteSpace($vault.NetUser)) {
                    $t | Add-Member -MemberType NoteProperty -Name "NetworkUser" -Value $vault.NetUser -Force
                    $mudou = $true; $campos += "$($t.TaskName).NetworkUser"
                }
                foreach ($nome in @("DbPassword", "NetworkPassword")) {
                    $propObj = $t.PSObject.Properties[$nome]
                    $valor = if ($null -ne $propObj) { "$($propObj.Value)".Trim() } else { "" }
                    $invalido = [string]::IsNullOrWhiteSpace($valor) -or ((Test-IsDpapiBlob $valor) -and ($null -eq (Unprotect-String $valor)))
                    if ($invalido -and $null -ne $vault) {
                        $padrao = if ($nome -eq "DbPassword") { $vault.DbPass } else { $vault.NetPass }
                        if (-not [string]::IsNullOrWhiteSpace($padrao)) {
                            $protegido = Protect-String $padrao
                            if ($null -ne $propObj) { $propObj.Value = $protegido }
                            else { $t | Add-Member -MemberType NoteProperty -Name $nome -Value $protegido -Force }
                            $mudou = $true; $campos += "$($t.TaskName).$nome"
                        }
                    } elseif (-not [string]::IsNullOrWhiteSpace($valor) -and -not (Test-IsDpapiBlob $valor)) {
                        $protegido = Protect-String $valor
                        if ($null -ne $propObj) { $propObj.Value = $protegido }
                        else { $t | Add-Member -MemberType NoteProperty -Name $nome -Value $protegido -Force }
                        $mudou = $true; $campos += "$($t.TaskName).$nome"
                    }
                }
            }

            if ($mudou) {
                $json = $cfg | ConvertTo-Json -Depth 10
                Write-TextFileAtomic -Path $configFile -Content $json -BackupPath "$configFile.bak"
                Log-Message "SEGURANCA: credencial(is) normalizada(s) ou convertida(s) neste servidor ($($campos -join ', ')). O config.json local nao guarda senha legivel."
            }
        }
    } catch {
        Log-Message "Aviso ao criptografar credenciais do config.json: $_"
    }
}

# Reseta a flag de boas-vindas do fibs_state.json para que o motor reenvie
# o e-mail de instalacao e check-up de saude na proxima rotina (ex.: apos atualizacao).
function Reset-WelcomeEmailState {
    try {
        $stFile = Join-Path $scriptDir "fibs_state.json"
        if (-not (Test-Path $stFile)) { return }
        $st = Read-JsonStateSafe -Path $stFile
        if ($null -ne $st) {
            $st.WelcomeEmailSent = $false
            if ($null -ne $st.PSObject.Properties["WelcomeEmailLastAttempt"]) {
                $st.WelcomeEmailLastAttempt = $null
            }
            Invoke-WithMecLock -Name "State" -Script {
                Save-JsonState -Path $stFile -Data $st -Depth 5
            }
            Log-Message "Estado de Boas-Vindas resetado: proxima rotina enviara o e-mail de confirmacao de instalacao/check-up."
        }
    } catch {
        Log-Message "Aviso ao resetar estado de boas-vindas: $_"
    }
}

# 1. SHIELD DE PRIORIDADE: Forca prioridade baixa para que o Sismotel e o Firebird nunca travem
try {
    [System.Diagnostics.Process]::GetCurrentProcess().PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal
} catch {}

$scriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$configFile = Join-Path $scriptDir "config.json"

if ([string]::IsNullOrWhiteSpace($TaskName)) {
    $TaskName = "BKP_SISMOTEL"
}

# Log individual por tarefa em subpasta dedicada com rotacao automatica (Teto 5 MB)
$logDir = Join-Path $scriptDir "logs"
if (-not (Test-Path $logDir)) {
    try { New-Item -ItemType Directory -Path $logDir -Force | Out-Null } catch {}
}
# Modos auxiliares (monitor, auditoria, atualizacao) tem log proprio. Antes eles
# escreviam no log da tarefa BKP_SISMOTEL, e o servico/startup guard confundiam essa
# escrita com "backup recente", pulando o backup de boot apos queda de energia.
$logName = if ($CheckExternalHealth) { "monitor_backup_log.txt" }
           elseif ($RunAuditOnly)    { "auditoria_log.txt" }
           elseif ($CheckUpdateOnly) { "liveupdate_log.txt" }
           elseif ($TestNetworkAccess) { "teste_rede_log.txt" }
           else                      { "backup_$($TaskName)_log.txt" }
$logFile = Join-Path $logDir $logName

# Funcao de Registro em Log com Rotacao Ativa (Limite 5 MB para evitar crescimento infinito)
# Usa Write-Host (e nao Write-Output): assim uma linha de log dentro de uma funcao
# nunca se mistura ao valor de retorno dela. O console redirecionado (AuditDialog)
# continua recebendo as linhas normalmente.
function Log-Message {
    param ([string]$Message)
    $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
    $logLine = "[$timestamp] [$TaskName] $Message"
    Write-Host $logLine
    try {
        if (Test-Path $logFile) {
            $f = Get-Item $logFile -ErrorAction SilentlyContinue
            if ($f -and $f.Length -ge 5MB) {
                $oldLog = "$logFile.old"
                if (Test-Path $oldLog) { Remove-Item $oldLog -Force -ErrorAction SilentlyContinue }
                Rename-Item -Path $logFile -NewName (Split-Path $oldLog -Leaf) -Force -ErrorAction SilentlyContinue
            }
        }
        Add-Content -Path $logFile -Value $logLine -Encoding UTF8 -ErrorAction SilentlyContinue
    } catch {}
}

# Funcao de Resolucao de Unidade Mapeada para Caminho UNC Real (Suporte a Windows Service / SYSTEM)
function Resolve-MappedDrivePath {
    param ([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $Path }
    $p = $Path.Trim()
    if ($p -match '^([A-Za-z]):\\?(.*)$') {
        $driveLetter = $matches[1].ToUpper()
        $subPath = $matches[2]

        # Unidade que existe NESTA sessao (disco fisico, particao, USB) e usada como
        # esta. Antes, uma letra local podia ser trocada pelo mapeamento de rede de
        # outro usuario que tivesse a mesma letra.
        $isLocalDisk = $false
        try {
            if (Test-Path "${driveLetter}:\") {
                $wmiLocal = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID='${driveLetter}:'" -ErrorAction SilentlyContinue
                if ($null -eq $wmiLocal -or $wmiLocal.DriveType -ne 4) { $isLocalDisk = $true }
            }
        } catch {}
        if ($isLocalDisk) { return $p }

        $remotePath = $null
        try {
            $regKey = "HKCU:\Network\$driveLetter"
            if (Test-Path $regKey) {
                $remotePath = (Get-ItemProperty -Path $regKey -Name "RemotePath" -ErrorAction SilentlyContinue).RemotePath
            }
        } catch {}

        if ([string]::IsNullOrWhiteSpace($remotePath)) {
            try {
                $userSids = Get-ChildItem "Registry::HKEY_USERS" -ErrorAction SilentlyContinue | Where-Object { $_.Name -match 'S-1-5-21-\d+-\d+-\d+-\d+$' }
                foreach ($sidKey in $userSids) {
                    $netKey = "$($sidKey.PSPath)\Network\$driveLetter"
                    if (Test-Path $netKey) {
                        $rp = (Get-ItemProperty -Path $netKey -Name "RemotePath" -ErrorAction SilentlyContinue).RemotePath
                        if (-not [string]::IsNullOrWhiteSpace($rp)) {
                            $remotePath = $rp
                            break
                        }
                    }
                }
            } catch {}
        }

        if ([string]::IsNullOrWhiteSpace($remotePath)) {
            try {
                $wmiDisk = Get-WmiObject -Class Win32_LogicalDisk -Filter "DeviceID='${driveLetter}:'" -ErrorAction SilentlyContinue
                if ($null -ne $wmiDisk -and -not [string]::IsNullOrWhiteSpace($wmiDisk.ProviderName)) {
                    $remotePath = $wmiDisk.ProviderName
                }
            } catch {}
        }

        if ([string]::IsNullOrWhiteSpace($remotePath)) {
            try {
                $netLines = net.exe use 2>$null
                foreach ($line in $netLines) {
                    if ($line -match "(?i)\b${driveLetter}:\s+(\\\\[^\s]+)") {
                        $remotePath = $matches[1]
                        break
                    }
                }
            } catch {}
        }

        # O mapeamento so e visivel sob SYSTEM enquanto o usuario dono esta logado
        # (hive carregado). Guardamos a ultima traducao conhecida para que a rotina
        # da madrugada, sem ninguem logado, use o mesmo caminho UNC.
        $cacheFile = Join-Path $scriptDir "mapped_drives_cache.json"
        if (-not [string]::IsNullOrWhiteSpace($remotePath)) {
            try {
                Invoke-WithMecLock -Name "State" -Script {
                    $cache = @{}
                    if (Test-Path $cacheFile) {
                        $cache = ConvertTo-HashtableCompat (Read-JsonStateSafe -Path $cacheFile)
                    }
                    if ($cache[$driveLetter] -ne $remotePath) {
                        $cache[$driveLetter] = $remotePath
                        Save-JsonState -Path $cacheFile -Data $cache
                    }
                }
            } catch {}
        } else {
            try {
                if (Test-Path $cacheFile) {
                    $cache = ConvertTo-HashtableCompat (Read-JsonStateSafe -Path $cacheFile)
                    if (-not [string]::IsNullOrWhiteSpace($cache[$driveLetter])) {
                        $remotePath = $cache[$driveLetter]
                        Log-Message "Unidade ${driveLetter}: nao visivel para esta conta; usando a ultima traducao conhecida: $remotePath"
                    }
                }
            } catch {}
        }

        if (-not [string]::IsNullOrWhiteSpace($remotePath)) {
            $remotePath = $remotePath.TrimEnd('\')
            if (-not [string]::IsNullOrWhiteSpace($subPath)) {
                return "$remotePath\$subPath"
            }
            return $remotePath
        }
    }
    return $p
}

# Login de rede "so para a rede" (LogonUser LOGON32_LOGON_NEW_CREDENTIALS + impersonacao).
# O processo continua SYSTEM para os arquivos locais e apresenta usuario/senha ao terminal.
# Prova de campo (SRVFIRENIGHT, Server 2016, 02/10/2026, tools\testar_rede_real.ps1):
# como SYSTEM o WNetAddConnection2 da v2.2.51 devolvia 1312 e a gravacao era negada;
# NEW_CREDENTIALS gravou. Cada login e uma sessao nova: nao herda conexao antiga do
# SYSTEM com o terminal (o antigo codigo 1219) e nada fica conectado depois.
# A senha so e conferida pelo terminal no acesso: senha errada aparece como acesso negado.
# A impersonacao vale para a thread atual; o motor roda numa thread so (powershell -File).
function Initialize-MecNetLogon {
    if (([System.Management.Automation.PSTypeName]'MecNetLogon').Type) { return $true }
    try {
        Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
public class MecNetLogon {
    [DllImport("advapi32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
    public static extern bool LogonUser(string user, string domain, string pass, int logonType, int provider, out IntPtr token);
    [DllImport("kernel32.dll", SetLastError = true)]
    public static extern bool CloseHandle(IntPtr handle);
}
'@ -ErrorAction Stop
    } catch {}
    return [bool](([System.Management.Automation.PSTypeName]'MecNetLogon').Type)
}

# Terminal responde na porta 445 em ate 2 s? Evita esperar 20-45 s por um terminal desligado.
function Test-SmbPort {
    param([string]$UNCPath)
    $hostOrIp = $UNCPath.TrimStart('\').Split('\')[0]
    try {
        $tcp = New-Object System.Net.Sockets.TcpClient
        try {
            $iar = $tcp.BeginConnect($hostOrIp, 445, $null, $null)
            if ($iar.AsyncWaitHandle.WaitOne(2000, $false) -and $tcp.Connected) { $tcp.EndConnect($iar); return $true }
        } finally { $tcp.Close() }
    } catch {}
    return $false
}

# Usuario sem dominio ("administrador") e conta local do TERMINAL: vira TERMINAL\administrador.
# "DOMINIO\usuario" e "usuario@dominio" sao usados como vieram.
function Split-NetworkUser {
    param([string]$User, [string]$UNCPath)
    if ($User.Contains('\')) { $p = $User.Split('\', 2); return @{ Domain = $p[0]; User = $p[1] } }
    if ($User.Contains('@')) { return @{ Domain = $null; User = $User } }
    return @{ Domain = $UNCPath.TrimStart('\').Split('\')[0]; User = $User }
}

# Abre o login de rede e passa a agir com ele. Devolve a sessao para Exit-NetworkCredential.
function Enter-NetworkCredential {
    param([string]$UNCPath, [string]$User, [string]$Password)
    if ([string]::IsNullOrWhiteSpace($UNCPath) -or [string]::IsNullOrWhiteSpace($User)) {
        return @{ Ok = $false; Code = -1; Error = "Credencial de rede vazia" }
    }
    if (-not (Initialize-MecNetLogon)) {
        return @{ Ok = $false; Code = -2; Error = "Nao foi possivel carregar o login de rede (compilador C# indisponivel)" }
    }
    try {
        $u = Split-NetworkUser -User $User -UNCPath $UNCPath
        $tok = [IntPtr]::Zero
        # LOGON32_LOGON_NEW_CREDENTIALS = 9, LOGON32_PROVIDER_WINNT50 = 3
        if (-not [MecNetLogon]::LogonUser($u.User, $u.Domain, $Password, 9, 3, [ref]$tok)) {
            $code = [System.Runtime.InteropServices.Marshal]::GetLastWin32Error()
            return @{ Ok = $false; Code = $code; Error = "LogonUser recusou o usuario de rede (codigo $code)" }
        }
        try {
            $ctx = [System.Security.Principal.WindowsIdentity]::Impersonate($tok)
        } catch {
            [MecNetLogon]::CloseHandle($tok) | Out-Null
            return @{ Ok = $false; Code = -3; Error = "Falha ao assumir o usuario de rede: $($_.Exception.Message)" }
        }
        $quem = if ($u.Domain) { "$($u.Domain)\$($u.User)" } else { $u.User }
        return @{ Ok = $true; Code = 0; Error = ""; Context = $ctx; Token = $tok; Account = $quem }
    } catch {
        return @{ Ok = $false; Code = -4; Error = "Excecao no login de rede: $($_.Exception.Message)" }
    }
}

# Volta a agir como o servico e fecha o login de rede. Pode ser chamada mais de uma vez.
function Exit-NetworkCredential {
    param($Session)
    if ($null -eq $Session -or -not $Session.Ok) { return }
    try { if ($null -ne $Session.Context) { $Session.Context.Undo(); $Session.Context = $null } } catch {}
    try { if ($Session.Token -ne [IntPtr]::Zero) { [MecNetLogon]::CloseHandle($Session.Token) | Out-Null; $Session.Token = [IntPtr]::Zero } } catch {}
}

# Senha recusada pelo terminal (o erro so aparece no acesso, nao no LogonUser)?
function Test-IsNetworkLogonFailure {
    param($ErrorRecord)
    $m = "$ErrorRecord $($ErrorRecord.Exception.InnerException)"
    return ($m -match '(?i)user name or password|nome de usu.rio ou (a )?senha|logon failure|falha de logon|1326|account is disabled|conta.*desativada|password has expired|senha.*expirou')
}

# Orientacao ao tecnico quando o terminal recusa o login de rede.
function Get-NetworkLoginHint {
    param([int]$Code)
    switch ($Code) {
        53   { return "Terminal desligado, fora da rede ou firewall bloqueando a porta 445." }
        86   { return "Senha incorreta para este usuario no terminal." }
        1326 { return "Senha ou usuario incorretos. Gere e rode o Setup TECNICO com o usuario e a senha corretos do terminal." }
        1331 { return "Conta de usuario desativada no Windows do terminal. Ative a conta ou use outra via Setup TECNICO." }
        1907 { return "Senha da conta expirada no terminal. Redefina a senha ou use conta sem expiracao." }
        default { return "Verifique se o compartilhamento esta acessivel e se a conta tem permissao." }
    }
}

# Credencial de rede (texto aberto) que o backup usaria para este destino UNC:
# a da tarefa que tem o destino; sem tarefa correspondente (destino ainda nao salvo
# no painel), a primeira tarefa com credencial. $null quando nao ha credencial.
function Get-NetworkCredentialForDestination {
    param([string]$Destination, $Tasks)
    if ([string]::IsNullOrWhiteSpace($Destination) -or $null -eq $Tasks) { return $null }
    $alvo = $Destination.Trim().TrimEnd('\', '/')
    $comCred = @($Tasks | Where-Object { $null -ne $_ -and -not [string]::IsNullOrWhiteSpace($_.NetworkUser) })
    if ($comCred.Count -eq 0) { return $null }
    $escolhida = $null
    foreach ($t in $comCred) {
        foreach ($d in @($t.Destinations)) {
            if ([string]::IsNullOrWhiteSpace($d)) { continue }
            $dn = (Resolve-MappedDrivePath $d.Trim()).TrimEnd('\', '/')
            if ($dn -ieq $alvo) { $escolhida = $t; break }
        }
        if ($null -ne $escolhida) { break }
    }
    if ($null -eq $escolhida) { $escolhida = $comCred[0] }
    $user = Unprotect-String $escolhida.NetworkUser
    if ([string]::IsNullOrWhiteSpace($user)) { return $null }
    $pass = if ([string]::IsNullOrWhiteSpace($escolhida.NetworkPassword)) { "" } else { Unprotect-String $escolhida.NetworkPassword }
    return @{ User = $user; Password = $pass; TaskName = $escolhida.TaskName }
}

# Identifica se uma unidade ou caminho pertence a uma particao reservada do sistema
# (ex: 'Reservado pelo Sistema', EFI, WinRE ou capacidade menor que 4 GB) para que
# nunca seja selecionada ou usada como destino de backup.
# Particao do sistema pelo ROTULO EXATO ou pelo tamanho (< 1 GB). Antes o rotulo era
# comparado por trecho (*esp*, *efi*, *boot*, *recupera*...) e discos de dados como
# "ESPELHO", "DESPESAS" ou "BKP_RECUPERACAO" eram descartados sem nenhum alerta.
function Test-IsReservedVolume {
    param([string]$Label, [double]$TotalBytes)
    if ($TotalBytes -gt 0 -and $TotalBytes -lt 1GB) { return $true }
    $l = "$Label".Trim().ToLowerInvariant()
    return ($l -match '^(system reserved|reservado pelo sistema|sistema reservado|recovery|recupera.{1,3}o|efi|esp|boot|winre|windows re tools|hp_recovery|lenovo_recovery)$')
}

function Test-IsSystemReservedDrive {
    param ([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.StartsWith("\\")) { return $false }
    try {
        $root = [System.IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrWhiteSpace($root)) { return $false }
        $driveLetter = $root.TrimEnd('\', '/')
        if (-not (Test-Path "${driveLetter}\")) { return $false }
        $di = New-Object System.IO.DriveInfo($driveLetter)
        if (-not $di.IsReady) { return $false }
        return (Test-IsReservedVolume -Label $di.VolumeLabel -TotalBytes $di.TotalSize)
    } catch {}
    return $false
}

# Localiza a subpasta raiz gravavel do Google Drive Desktop (My Drive em Windows em
# ingles, Meu Drive em portugues, etc.). A raiz X:\ do Google Drive virtual nao aceita
# criacao de pastas diretamente (erro Could not find file 'G:\BKP_SISMOTEL').
function Get-GoogleDriveRootSubfolder {
    param([string]$DriveRoot)
    if ([string]::IsNullOrWhiteSpace($DriveRoot) -or $DriveRoot.StartsWith("\\")) { return $null }
    try {
        $root = [System.IO.Path]::GetPathRoot($DriveRoot)
        if ([string]::IsNullOrWhiteSpace($root) -or -not (Test-Path -LiteralPath $root)) { return $null }
        foreach ($nome in @("My Drive", "Meu Drive", "Mi unidad", "Mon Drive", "Meine Ablage", "Il mio Drive")) {
            $cand = Join-Path $root $nome
            if (Test-Path -LiteralPath $cand -PathType Container) { return $cand }
        }
    } catch {}
    return $null
}

function Test-IsGoogleDrivePath {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.StartsWith("\\")) { return $false }
    if ($Path -match '(?i)(\\|/)(My Drive|Meu Drive|Mi unidad|Mon Drive|Meine Ablage|Il mio Drive)(\\|/|$)') { return $true }
    try {
        $root = [System.IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrWhiteSpace($root)) { return $false }
        if ($null -ne (Get-GoogleDriveRootSubfolder -DriveRoot $root)) { return $true }
        $di = New-Object System.IO.DriveInfo($root.TrimEnd('\', '/'))
        if ($di.IsReady -and "$($di.VolumeLabel)" -match '(?i)Google\s*Drive') { return $true }
    } catch {}
    return $false
}

# Traduz G:\BKP_SISMOTEL (ou G:\Meu Drive\BKP_SISMOTEL num Windows em ingles) para a
# subpasta real do Google Drive naquela maquina (ex: G:\My Drive\BKP_SISMOTEL). Discos
# locais comuns (C:, D:, E:) nao possuem My Drive/Meu Drive na raiz e ficam intocados.
function Resolve-GoogleDriveDestinationPath {
    param([string]$Path, [string]$DefaultFolder = "BKP_SISMOTEL")
    if ([string]::IsNullOrWhiteSpace($Path) -or $Path.StartsWith("\\")) { return $Path }
    if ([string]::IsNullOrWhiteSpace($DefaultFolder)) { $DefaultFolder = "BKP_SISMOTEL" }
    $p = $Path.Trim().Trim('"', "'").TrimEnd('\', '/')
    if ($p -notmatch '^([A-Za-z]:)(?:\\(.*))?$') { return $Path }
    $drive = $matches[1].ToUpper() + "\"
    $rel = if ($matches[2]) { $matches[2].TrimStart('\', '/') } else { "" }
    $gdRoot = Get-GoogleDriveRootSubfolder -DriveRoot $drive
    if ([string]::IsNullOrWhiteSpace($gdRoot)) { return $Path }
    $gdLeaf = Split-Path $gdRoot -Leaf

    if ([string]::IsNullOrWhiteSpace($rel) -or ($rel -ieq $gdLeaf)) {
        return (Join-Path $gdRoot $DefaultFolder)
    }
    if ($rel.StartsWith("$gdLeaf\", [System.StringComparison]::OrdinalIgnoreCase)) {
        return (Join-Path $gdRoot ($rel.Substring($gdLeaf.Length + 1)))
    }
    if ($rel -match '^(?i)(My Drive|Meu Drive|Mi unidad|Mon Drive|Meine Ablage|Il mio Drive)(?:\\(.*))?$') {
        $sub = $matches[2]
        if ([string]::IsNullOrWhiteSpace($sub)) { return (Join-Path $gdRoot $DefaultFolder) }
        return (Join-Path $gdRoot $sub)
    }
    if (-not (Test-Path -LiteralPath $p)) {
        return (Join-Path $gdRoot $rel)
    }
    return $Path
}

function Update-GoogleDriveDestinationInConfig {
    param([string]$OldPath, [string]$NewPath)
    if ([string]::IsNullOrWhiteSpace($OldPath) -or [string]::IsNullOrWhiteSpace($NewPath) -or ($OldPath -ieq $NewPath)) { return }
    try {
        if (-not (Test-Path $configFile)) { return }
        Invoke-WithMecLock -Name "Config" -Script {
            $cfg = Read-ConfigData
            if ($null -eq $cfg -or $null -eq $cfg.Tasks) { return }
            $changed = $false
            foreach ($t in @($cfg.Tasks)) {
                if ($null -eq $t.Destinations) { continue }
                $newDests = @()
                $taskChanged = $false
                foreach ($d in @($t.Destinations)) {
                    if ("$d".Trim().TrimEnd('\', '/') -ieq $OldPath.Trim().TrimEnd('\', '/')) {
                        if ($newDests -notcontains $NewPath) { $newDests += $NewPath }
                        $taskChanged = $true
                        $changed = $true
                    } else {
                        if ($newDests -notcontains $d) { $newDests += $d }
                    }
                }
                if ($taskChanged) { $t.Destinations = $newDests }
            }
            if ($changed) {
                $json = $cfg | ConvertTo-Json -Depth 10
                Write-TextFileAtomic -Path $configFile -Content $json -BackupPath "$configFile.bak"
                Log-Message "Configuracao atualizada automaticamente: '$OldPath' -> '$NewPath'"
            }
        }
    } catch {}
}

# ==============================================================================
# BACKUP EM REDE: o acesso e escolhido sozinho, por destino UNC
# O servico roda como SYSTEM (Sessao 0), onde drives mapeados e credenciais do
# usuario nao existem. Ordem tentada ate gravar:
#   1. Conta do servidor, sem senha (dominio com a pasta liberada para o servidor).
#   2. NetworkUser/NetworkPassword da tarefa, com login "so para a rede"
#      (Enter-NetworkCredential). Funciona com o servidor bloqueado.
#   3. Usuario logado no servidor (Copy-ViaLoggedOnUser), com o mesmo acesso do
#      Explorer (como o FIBS original).
# A senha de rede nunca fica em texto puro no disco: e cifrada com DPAPI.
# ==============================================================================
function Test-IsSystemAccount {
    try { return [System.Security.Principal.WindowsIdentity]::GetCurrent().IsSystem } catch { return $false }
}

# Falta de permissao (e nao rede fora do ar): repetir com a mesma conta nao adianta.
# Abre a raiz \\terminal\pasta e devolve $null (abriu) ou a excecao certa. Test-Path so
# responde "nao": o motor tratava "sem permissao" como "terminal desligado" e nem tentava
# o usuario e senha de rede (KIBBUTZ, 04/10/2026, \\DESKTOP-K9GPBOS\c$). Se o terminal
# responde na porta 445, a falha e de permissao e o proximo acesso deve ser tentado.
function New-UncRootError {
    param([string]$Root, [bool]$PortaSmbOk)
    $erro = $null
    try {
        [void][System.IO.Directory]::GetDirectories($Root)
        return $null
    } catch {
        $erro = $_.Exception
        if ($erro -is [System.Management.Automation.MethodInvocationException] -and $null -ne $erro.InnerException) { $erro = $erro.InnerException }
    }
    $detalhe = "$($erro.Message)".Trim()
    if ($PortaSmbOk -or $erro -is [System.UnauthorizedAccessException] -or $detalhe -match '(?i)access.*denied|acesso.*negado|logon|user name or password|usu.rio ou (a )?senha') {
        return (New-Object System.UnauthorizedAccessException("Sem permissao para esta conta em '$Root' (o terminal responde na rede): $detalhe"))
    }
    return (New-Object System.IO.IOException("O compartilhamento base '$Root' esta inacessivel ou nao existe no servidor remoto: $detalhe"))
}

function Test-IsAccessDeniedError {
    param($ErrorRecord)
    $ex = $ErrorRecord.Exception
    if ($ex -is [System.UnauthorizedAccessException]) { return $true }
    $msg = "$($ex.Message) $($ex.InnerException.Message)"
    return ($msg -match '(?i)access.*denied|acesso.*negado')
}

# Usuarios com sessao aberta no servidor (donos do explorer.exe), sem repetir.
function Get-LoggedOnUsers {
    $users = @()
    try {
        if (Get-Command Get-CimInstance -ErrorAction SilentlyContinue) {
            foreach ($p in @(Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)) {
                try {
                    $o = Invoke-CimMethod -InputObject $p -MethodName GetOwner -ErrorAction Stop
                    if ($o.ReturnValue -eq 0 -and -not [string]::IsNullOrWhiteSpace($o.User)) {
                        $u = if ([string]::IsNullOrWhiteSpace($o.Domain)) { "$($o.User)" } else { "$($o.Domain)\$($o.User)" }
                        if ($users -notcontains $u) { $users += $u }
                    }
                } catch {}
            }
        }
    } catch {}
    if ($users.Count -eq 0) {
        try {
            foreach ($p in @(Get-WmiObject Win32_Process -Filter "Name='explorer.exe'" -ErrorAction Stop)) {
                try {
                    $o = $p.GetOwner()
                    if ($null -ne $o -and $o.ReturnValue -eq 0 -and -not [string]::IsNullOrWhiteSpace($o.User)) {
                        $u = if ([string]::IsNullOrWhiteSpace($o.Domain)) { "$($o.User)" } else { "$($o.Domain)\$($o.User)" }
                        if ($users -notcontains $u) { $users += $u }
                    }
                } catch {}
            }
        } catch {}
    }
    # Sem virgula: ",@()" viraria "1 usuario vazio" em @(Get-LoggedOnUsers)
    return $users
}

# Script que roda NA SESSAO DO USUARIO: copia, confere SHA-256 e aplica a retencao do
# prefixo no destino (a conta do servidor pode nao ter permissao de apagar la). MODE=PROBE
# so grava, le e apaga um arquivo de teste. Resposta: OK|FALHA <TAB> usuario <TAB> ...
function Get-UserSessionCopyScript {
    return @'
param([string]$JobFile)
$res = $null
$quem = $(try { [Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "?" })
$r = "FALHA`t$quem`tpedido ilegivel"
try {
    $job = @{}
    foreach ($l in (Get-Content -LiteralPath $JobFile -Encoding UTF8)) { $p = $l.Split("`t", 2); if ($p.Length -eq 2) { $job[$p[0]] = $p[1] } }
    $res = $job["RESULT"]
    $dest = $job["DESTDIR"]
    if ($dest -match '^([A-Za-z]:)(?:\\(.*))?$' -and -not (Test-Path -LiteralPath $dest)) {
        $drv = $matches[1].ToUpper() + "\"
        $rel = if ($matches[2]) { $matches[2].TrimStart('\', '/') } else { "" }
        foreach ($gd in @("My Drive", "Meu Drive", "Mi unidad", "Mon Drive", "Meine Ablage", "Il mio Drive")) {
            $gdPath = Join-Path $drv $gd
            if (Test-Path -LiteralPath $gdPath -PathType Container) {
                if ([string]::IsNullOrEmpty("$rel".Trim()) -or ($rel -ieq $gd)) {
                    $dest = Join-Path $gdPath "BKP_SISMOTEL"
                } elseif ($rel -match '^(?i)(My Drive|Meu Drive|Mi unidad|Mon Drive|Meine Ablage|Il mio Drive)(?:\\(.*))?$') {
                    $sub = if ($matches[2]) { $matches[2] } else { "BKP_SISMOTEL" }
                    $dest = Join-Path $gdPath $sub
                } else {
                    $dest = Join-Path $gdPath $rel
                }
                break
            }
        }
    }
    if (-not (Test-Path -LiteralPath $dest)) {
        # \\terminal\pasta que nao abre: New-Item na raiz do compartilhamento so devolve
        # "The path is not of a legal form" e esconde a causa real.
        if ($dest.StartsWith("\\")) {
            $partes = $dest.TrimStart('\').Split('\')
            $raiz = "\\" + $partes[0] + "\" + $(if ($partes.Length -gt 1) { $partes[1] } else { "" })
            if ($partes.Length -le 2 -or -not (Test-Path -LiteralPath $raiz)) {
                throw "a pasta compartilhada '$raiz' nao abre nem para este usuario (terminal desligado, nome do computador mudou ou compartilhamento removido)"
            }
        }
        New-Item -ItemType Directory -Path $dest -Force -ErrorAction Stop | Out-Null
    }
    if ($job["MODE"] -eq "PROBE") {
        $probe = Join-Path $dest (".mecshield_teste_{0}.tmp" -f [Guid]::NewGuid().ToString("N"))
        try {
            [IO.File]::WriteAllText($probe, "MEC Shield")
            if ([IO.File]::ReadAllText($probe) -ne "MEC Shield") { throw "arquivo de teste lido com conteudo diferente" }
        } finally { Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue }
        $r = "OK`t$quem`t$dest`t0"
    } else {
        $pfx = [regex]::Escape($job["PREFIX"])
        try {
            if (-not $dest.StartsWith("\\")) {
                $srcLen = (Get-Item -LiteralPath $job["SRC"]).Length
                $di = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($dest))
                if ($di.IsReady -and $di.AvailableFreeSpace -lt ($srcLen + 536870912)) {
                    $initFree = [long]$di.AvailableFreeSpace
                    $freedBytes = [long]0
                    $antigosGuard = @(Get-ChildItem -LiteralPath $dest -ErrorAction SilentlyContinue | Where-Object {
                        -not $_.PSIsContainer -and ($_.Name -match "^${pfx}[-_]\d{4,}\.(GZ|zip)$" -or $_.Name -match "^${pfx}[-_]\d{8}_\d{6}\.(GZ|zip)$")
                    } | Sort-Object LastWriteTime -Descending | Select-Object -Skip 3)
                    [array]::Reverse($antigosGuard)
                    foreach ($fg in $antigosGuard) {
                        $effFree = [Math]::Max([long]$di.AvailableFreeSpace, ($initFree + $freedBytes))
                        if ($effFree -ge ($srcLen + 536870912)) { break }
                        $fgLen = [long]$fg.Length
                        Remove-Item -LiteralPath $fg.FullName -Force -ErrorAction SilentlyContinue
                        if (-not (Test-Path -LiteralPath $fg.FullName)) { $freedBytes += $fgLen }
                    }
                }
            }
        } catch {}
        $final = Join-Path $dest (Split-Path $job["SRC"] -Leaf)
        try {
            [IO.File]::Copy($job["SRC"], $final, $true)
        } catch {
            Copy-Item -LiteralPath $job["SRC"] -Destination $final -Force -ErrorAction Stop
        }
        # SHA-256 pelo .NET: Get-FileHash nao existe no PowerShell 2/3
        $fs = [IO.File]::Open($final, 'Open', 'Read', 'Read')
        $alg = [Security.Cryptography.SHA256]::Create()
        try { $sha = [BitConverter]::ToString($alg.ComputeHash($fs)).Replace("-", "") } finally { $alg.Clear(); $fs.Close() }
        if ($sha -ne $job["SHA"]) {
            Remove-Item -LiteralPath $final -Force -ErrorAction SilentlyContinue
            throw "SHA-256 da copia nao confere com a origem (arquivo chegou alterado)"
        }
        $keep = 30; [void][int]::TryParse($job["KEEP"], [ref]$keep); if ($keep -lt 1) { $keep = 1 }
        $velhos = @(Get-ChildItem -LiteralPath $dest -ErrorAction SilentlyContinue | Where-Object {
            -not $_.PSIsContainer -and ($_.Name -match "^${pfx}[-_]\d{4,}\.(GZ|zip)$" -or $_.Name -match "^${pfx}[-_]\d{8}_\d{6}\.(GZ|zip)$")
        } | Sort-Object LastWriteTime -Descending | Select-Object -Skip $keep)
        foreach ($f in $velhos) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        $r = "OK`t$quem`t$final`t$($velhos.Length)"
    }
} catch {
    $r = "FALHA`t$quem`t$(($_.Exception.Message -replace '[\r\n\t]+', ' '))"
}
if ($res) {
    [IO.File]::WriteAllText("$res.tmp", $r)
    Move-Item -LiteralPath "$res.tmp" -Destination $res -Force
}
'@
}

# Roda o script na sessao do usuario por uma tarefa agendada temporaria ("somente
# quando o usuario estiver logado": o Windows nao pede senha) e espera a resposta.
function Invoke-AsLoggedOnUser {
    param([string]$User, [string]$HelperFile, [string]$JobFile, [string]$ResultFile, [int]$TimeoutSec = 900, [switch]$Limited)
    $nome = "Copia_Rede_" + [Guid]::NewGuid().ToString("N").Substring(0, 12)
    if (Get-Command Register-ScheduledTask -ErrorAction SilentlyContinue) {
        try {
            $act = New-ScheduledTaskAction -Execute "powershell.exe" -Argument ("-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"{0}`" -JobFile `"{1}`"" -f $HelperFile, $JobFile)
            $set = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Seconds ($TimeoutSec + 120))
            try {
                # Unidade do usuario (Google Drive, OneDrive) ou token normal do Explorer:
                # um processo elevado pode nao enxergar a sessao SMB/letra aberta no Explorer.
                if ($Limited) { throw "nivel normal pedido" }
                $prn = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Highest
                Register-ScheduledTask -TaskPath "\MEC_Shield\" -TaskName $nome -Action $act -Principal $prn -Settings $set -Force -ErrorAction Stop | Out-Null
                Start-ScheduledTask -TaskPath "\MEC_Shield\" -TaskName $nome -ErrorAction Stop
            } catch {
                # Privilegio maximo recusado para este usuario ou nivel normal solicitado: roda no nivel normal dele
                $prn = New-ScheduledTaskPrincipal -UserId $User -LogonType Interactive -RunLevel Limited
                Register-ScheduledTask -TaskPath "\MEC_Shield\" -TaskName $nome -Action $act -Principal $prn -Settings $set -Force -ErrorAction Stop | Out-Null
                Start-ScheduledTask -TaskPath "\MEC_Shield\" -TaskName $nome -ErrorAction Stop
            }
            $limite = (Get-Date).AddSeconds($TimeoutSec)
            $ciclos = 0
            while ((Get-Date) -lt $limite -and -not (Test-Path $ResultFile)) {
                Start-Sleep -Seconds 2
                $ciclos++
                if ($ciclos -ge 2 -and -not (Test-Path $ResultFile) -and (Get-Command Get-ScheduledTask -ErrorAction SilentlyContinue)) {
                    try {
                        $stTask = Get-ScheduledTask -TaskPath "\MEC_Shield\" -TaskName $nome -ErrorAction Stop
                        if ($null -ne $stTask -and $null -ne $stTask.State -and "$($stTask.State)" -ne "Running" -and "$($stTask.State)" -ne "Queued") {
                            Start-Sleep -Seconds 1
                            break
                        }
                    } catch {}
                }
            }
        } finally {
            try { Unregister-ScheduledTask -TaskPath "\MEC_Shield\" -TaskName $nome -Confirm:$false -ErrorAction SilentlyContinue } catch {}
        }
    } else {
        # Fallback Windows 7 / Server 2008 R2 (onde o modulo ScheduledTasks nao existe):
        # usa schtasks.exe com XML de LogonType InteractiveToken.
        $tn = "MEC_Shield\$nome"
        $xmlFile = Join-Path ([System.IO.Path]::GetTempPath()) ("mec_task_" + $nome + ".xml")
        try {
            $escUser = [System.Security.SecurityElement]::Escape($User)
            $escArgs = [System.Security.SecurityElement]::Escape(("-NoProfile -NonInteractive -WindowStyle Hidden -ExecutionPolicy Bypass -File `"{0}`" -JobFile `"{1}`"" -f $HelperFile, $JobFile))
            $levels = if ($Limited) { @("LeastPrivilege") } else { @("HighestAvailable", "LeastPrivilege") }
            $created = $false
            foreach ($rl in $levels) {
                $xml = @"
<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <Principals>
    <Principal id="Author">
      <UserId>$escUser</UserId>
      <LogonType>InteractiveToken</LogonType>
      <RunLevel>$rl</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <StartWhenAvailable>false</StartWhenAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT$($TimeoutSec + 120)S</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>powershell.exe</Command>
      <Arguments>$escArgs</Arguments>
    </Exec>
  </Actions>
</Task>
"@
                [System.IO.File]::WriteAllText($xmlFile, $xml, [System.Text.Encoding]::Unicode)
                & schtasks.exe /Create /TN $tn /XML $xmlFile /F 2>&1 | Out-Null
                if ($LASTEXITCODE -eq 0) { $created = $true; break }
            }
            if (-not $created) { throw "schtasks nao conseguiu registrar a tarefa temporaria para '$User'" }
            & schtasks.exe /Run /TN $tn 2>&1 | Out-Null
            $limite = (Get-Date).AddSeconds($TimeoutSec)
            while ((Get-Date) -lt $limite -and -not (Test-Path $ResultFile)) { Start-Sleep -Seconds 2 }
        } finally {
            try { & schtasks.exe /Delete /TN $tn /F 2>&1 | Out-Null } catch {}
            try { if (Test-Path $xmlFile) { Remove-Item $xmlFile -Force -ErrorAction SilentlyContinue } } catch {}
        }
    }
}

# Copia (ou testa, com -Probe) um destino de rede pela sessao de cada usuario logado,
# ate um conseguir. Tenta os dois tokens UAC do usuario (o nivel pedido e, se falhar, o
# outro nivel: Limited = mesmo token do explorer.exe; Highest = token elevado do painel),
# pois no Windows com UAC ativo a sessao SMB aberta no Explorer nao existe no token elevado.
# Devolve Ok, User, FinalPath, Removed e Message.
function Copy-ViaLoggedOnUser {
    param(
        [string]$DestDir,
        [string]$SourceFile = "",
        [string]$Prefix = "BKP_SISMOTEL",
        [int]$Keep = 30,
        [string]$ExpectedSha = "",
        [switch]$Probe,
        [int]$TimeoutSec = 900,
        [string]$WorkRoot = "",
        [switch]$NivelNormal
    )
    $users = @(Get-LoggedOnUsers)
    if ($users.Count -eq 0) {
        return (New-Object PSObject -Property @{ Ok = $false; User = ""; FinalPath = ""; Removed = 0; Message = "nenhum usuario logado no servidor para fazer a copia pela sessao dele" })
    }
    $base = if ([string]::IsNullOrWhiteSpace($WorkRoot)) { Join-Path $env:ProgramData "MEC_Shield\rede" } else { $WorkRoot }
    $falhas = @()
    $niveisTentativa = @([bool]$NivelNormal, (-not [bool]$NivelNormal))
    foreach ($u in $users) {
        $jobDir = Join-Path $base ([Guid]::NewGuid().ToString("N"))
        try {
            New-Item -ItemType Directory -Path $jobDir -Force -ErrorAction Stop | Out-Null
            & icacls.exe $base /grant "${u}:(RX)" /Q 2>&1 | Out-Null
            & icacls.exe $jobDir /grant "${u}:(OI)(CI)M" /Q 2>&1 | Out-Null
            if (-not $Probe -and -not [string]::IsNullOrWhiteSpace($SourceFile)) {
                $srcParent = Split-Path $SourceFile -Parent
                if (-not [string]::IsNullOrWhiteSpace($srcParent)) {
                    & icacls.exe $srcParent /grant "${u}:(RX)" /Q 2>&1 | Out-Null
                }
                & icacls.exe $SourceFile /grant "${u}:(R)" /Q 2>&1 | Out-Null
            }
            $helper = Join-Path $jobDir "copia_rede.ps1"
            [System.IO.File]::WriteAllText($helper, (Get-UserSessionCopyScript), [System.Text.Encoding]::ASCII)
            $jobFile = Join-Path $jobDir "pedido.txt"
            $resFile = Join-Path $jobDir "resposta.txt"
            $modo = if ($Probe) { "PROBE" } else { "COPY" }
            $linhas = @("MODE`t$modo", "DESTDIR`t$DestDir", "SRC`t$SourceFile", "PREFIX`t$Prefix", "KEEP`t$Keep", "SHA`t$ExpectedSha", "RESULT`t$resFile")
            [System.IO.File]::WriteAllText($jobFile, ($linhas -join "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
            $ultimoErroUsuario = ""
            foreach ($usarLimited in $niveisTentativa) {
                if (Test-Path $resFile) { Remove-Item $resFile -Force -ErrorAction SilentlyContinue }
                Invoke-AsLoggedOnUser -User $u -HelperFile $helper -JobFile $jobFile -ResultFile $resFile -TimeoutSec $TimeoutSec -Limited:$usarLimited
                if (-not (Test-Path $resFile)) {
                    $ultimoErroUsuario = "${u}: sem resposta em $TimeoutSec s"
                    continue
                }
                $p = ([System.IO.File]::ReadAllText($resFile)).Split("`t")
                if ($p[0] -eq "OK") {
                    $removidos = 0; if ($p.Count -ge 4) { [void][int]::TryParse($p[3], [ref]$removidos) }
                    $final = if ($p.Count -ge 3) { $p[2] } else { "" }
                    return (New-Object PSObject -Property @{ Ok = $true; User = $p[1]; FinalPath = $final; Removed = $removidos; Message = "OK" })
                }
                $ultimoErroUsuario = "$($p[1]): $(if ($p.Count -ge 3) { $p[2] } else { 'falha sem detalhe' })"
            }
            if (-not [string]::IsNullOrWhiteSpace($ultimoErroUsuario)) { $falhas += $ultimoErroUsuario }
        } catch {
            $falhas += "${u}: $($_.Exception.Message)"
        } finally {
            try { Remove-Item $jobDir -Recurse -Force -ErrorAction SilentlyContinue } catch {}
        }
    }
    return (New-Object PSObject -Property @{ Ok = $false; User = ""; FinalPath = ""; Removed = 0; Message = ($falhas -join " | ") })
}

# Grava, le e apaga um arquivo de prova. Devolve "" se deu certo ou a mensagem de erro.
function Test-WriteProbe {
    param([string]$Dir)
    $probe = Join-Path $Dir (".mecshield_teste_{0}.tmp" -f ([Guid]::NewGuid().ToString("N")))
    try {
        if (-not (Test-Path $Dir)) { throw "pasta inacessivel ou inexistente para a conta do servidor" }
        [System.IO.File]::WriteAllText($probe, "MEC Shield - teste de gravacao $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')")
        $lido = [System.IO.File]::ReadAllText($probe)
        if ($lido -notmatch '^MEC Shield - teste de gravacao') { throw "arquivo de teste lido com conteudo diferente" }
        return ""
    } catch {
        $m = "$($_.Exception.Message)".Trim()
        if ([string]::IsNullOrWhiteSpace($m)) { $m = "$_" }
        return $m
    } finally {
        try { if (Test-Path $probe) { Remove-Item $probe -Force -ErrorAction SilentlyContinue } } catch {}
    }
}

# Teste de gravacao real no destino, executado pela interface como SYSTEM (tarefa
# agendada temporaria): mesma ordem do backup automatico -- conta do servidor sem
# senha, depois usuario e senha de rede da tarefa (login "so para a rede") e, por
# ultimo, a sessao do usuario logado.
# Antes o teste ignorava a credencial e dava falha onde o backup real gravava.
function Invoke-NetworkAccessTest {
    param([string[]]$Destinations, $Tasks)
    $results = @()
    foreach ($d in $Destinations) {
        if ([string]::IsNullOrWhiteSpace($d)) { continue }
        $dest = (Resolve-MappedDrivePath $d.Trim()).TrimEnd('\', '/')
        $dest = (Resolve-GoogleDriveDestinationPath -Path $dest).TrimEnd('\', '/')
        $direto = Test-WriteProbe -Dir $dest
        if ([string]::IsNullOrWhiteSpace($direto)) {
            $results += (New-Object PSObject -Property @{ Destination = $dest; Ok = $true; Message = "Gravacao direta pelo servico, sem senha: OK (funciona 24h, mesmo sem ninguem logado)." })
            continue
        }
        if (-not (Test-IsSystemAccount)) {
            $results += (New-Object PSObject -Property @{ Destination = $dest; Ok = $false; Message = "Falha: $direto" })
            continue
        }
        $comSenha = ""
        if ($dest.StartsWith("\\")) {
            $cred = Get-NetworkCredentialForDestination -Destination $dest -Tasks $Tasks
            if ($null -ne $cred) {
                $usuariosRede = @($cred.User)
                if (-not $cred.User.Contains('\') -and -not $cred.User.Contains('@')) {
                    try {
                        $csNet = Get-WmiObject Win32_ComputerSystem -ErrorAction SilentlyContinue
                        if ($null -ne $csNet -and $csNet.PartOfDomain -and -not [string]::IsNullOrWhiteSpace($csNet.Domain)) {
                            $domCurto = "$($csNet.Domain)".Split('.')[0].Trim()
                            if (-not [string]::IsNullOrWhiteSpace($domCurto)) { $usuariosRede += "$domCurto\$($cred.User)" }
                        }
                    } catch {}
                }
                $gravouComSenha = $false
                foreach ($uRede in $usuariosRede) {
                    $s = Enter-NetworkCredential -UNCPath $dest -User $uRede -Password $cred.Password
                    if ($s.Ok) {
                        try { $comSenha = Test-WriteProbe -Dir $dest } finally { Exit-NetworkCredential $s }
                        if ([string]::IsNullOrWhiteSpace($comSenha)) {
                            $results += (New-Object PSObject -Property @{ Destination = $dest; Ok = $true; Message = "Gravacao pelo servico com o usuario de rede '$($s.Account)': OK (funciona 24h, mesmo sem ninguem logado)." })
                            $gravouComSenha = $true
                            break
                        }
                        if ($comSenha -match '(?i)user name or password|nome de usu.rio ou (a )?senha|logon failure|falha de logon') {
                            $comSenha = "terminal recusou o usuario '$($s.Account)': $(Get-NetworkLoginHint -Code 1326)"
                        }
                        $comSenha = "Com usuario de rede '$($s.Account)': $comSenha"
                    } else {
                        $comSenha = "Login de rede como '$uRede' nao abriu: $($s.Error)"
                    }
                }
                if ($gravouComSenha) { continue }
            } else {
                $comSenha = "Sem usuario e senha de rede configurados"
            }
            $direto = "$direto | $comSenha"
        }
        $v = Copy-ViaLoggedOnUser -DestDir $dest -Probe -TimeoutSec 120 -NivelNormal:(-not $dest.StartsWith("\\"))
        if ($v.Ok) {
            $results += (New-Object PSObject -Property @{ Destination = $dest; Ok = $true; Message = "Grava pelo usuario logado ($($v.User)). Precisa de alguem logado no servidor para a copia de rede (o backup local continua 24h). Servico: $direto" })
        } else {
            $results += (New-Object PSObject -Property @{ Destination = $dest; Ok = $false; Message = "Servico: $direto | Usuario logado: $($v.Message)" })
        }
    }
    return $results
}

# Pedido/resposta do teste em arquivos texto (TAB) na pasta temp da instalacao, que so
# SYSTEM e Administradores gravam.
function Invoke-NetworkAccessTestFromRequest {
    param([string]$RequestFile, [string]$ResultFile)
    $dests = @()
    if (Test-Path $RequestFile) {
        foreach ($line in (Get-Content $RequestFile -Encoding UTF8)) {
            $p = $line.Split("`t", 2)
            if ($p.Count -eq 2 -and $p[0] -eq "DEST") { $dests += $p[1].Trim() }
        }
        Remove-Item $RequestFile -Force -ErrorAction SilentlyContinue
    }
    $ident = $(try { [System.Security.Principal.WindowsIdentity]::GetCurrent().Name } catch { "desconhecida" })
    $out = @("IDENT`t$ident")
    if ($dests.Count -eq 0) {
        $out += "FALHA`t-`tPedido de teste vazio ou ilegivel."
    } else {
        # Mesma credencial de rede que o backup automatico usa (config.json da instalacao)
        $cfg = $(try { Read-ConfigData } catch { $null })
        $tasks = if ($null -ne $cfg) { @($cfg.Tasks) } else { @() }
        foreach ($r in (Invoke-NetworkAccessTest -Destinations $dests -Tasks $tasks)) {
            $status = if ($r.Ok) { "OK" } else { "FALHA" }
            $out += "$status`t$($r.Destination)`t$(($r.Message -replace '[\r\n\t]+', ' '))"
        }
    }
    Write-TextFileAtomic -Path $ResultFile -Content ($out -join "`r`n")
}

# ==============================================================================
# MODULO DE VERIFICACAO DE INTEGRIDADE DO BACKUP
# ==============================================================================
# Um backup que chega corrompido no destino e pior que backup nenhum, porque passa
# a falsa sensacao de protecao. Aqui o GZ e aberto e LIDO de volta antes de o .fbk
# de origem ser descartado, e cada copia gravada e conferida byte a byte contra a
# origem antes de a politica de retencao apagar os backups antigos.
#
# NOTA TECNICA: no .NET Framework, ler o stream de uma entrada de GZ ate o fim NAO
# valida o CRC32 (isso so acontece no .NET moderno), e a propriedade Crc32 da entrada
# nao existe nesta versao. Por isso a conferencia e feita com SHA-256 do conteudo
# descompactado contra o hash do .fbk original: detecta corrupcao silenciosa, e a
# abertura do arquivo detecta truncamento (diretorio central ausente).

# SHA-256 direto pelo .NET. NAO usar Get-FileHash: ele nao existe no PowerShell 2/3 e o
# -InputStream so existe a partir do 5.0. Em servidor com PowerShell 4 (Windows Server
# 2012 R2) o portao do GZ falhava em TODA rotina e nenhum backup era gravado.
function Get-Sha256OfStream {
    param([System.IO.Stream]$Stream)
    $res = Get-Sha256OfStreamWithMetrics -Stream $Stream
    if ($null -ne $res) { return $res.Hash }
    return $null
}

function Get-Sha256OfStreamWithMetrics {
    param([System.IO.Stream]$Stream)
    $alg = [System.Security.Cryptography.SHA256]::Create()
    $buf = New-Object byte[] (1024 * 1024)
    [long]$total = 0
    try {
        while (($read = $Stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $total += $read
            $alg.TransformBlock($buf, 0, $read, $buf, 0) | Out-Null
        }
        $alg.TransformFinalBlock($buf, 0, 0) | Out-Null
        $hash = [System.BitConverter]::ToString($alg.Hash).Replace("-", "")
        return @{ Hash = $hash; BytesRead = $total }
    } catch {
        return $null
    } finally {
        $alg.Clear()
    }
}

function Get-Sha256OfFile {
    param([string]$Path)
    try {
        $fs = [System.IO.File]::Open($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::Read)
        try { return Get-Sha256OfStream -Stream $fs } finally { $fs.Close() }
    } catch { return $null }
}

# Detecta o formato real do arquivo .GZ pelos magic bytes:
#   50 4B 03 04 = ZIP  (formato padrao do FIBS via ZipFile::Open)
#   1F 8B       = GZIP nativo (gerado por ferramentas externas: 7-Zip, gzip.exe, etc.)
#   52 61 72 21 1A 07 00    = RAR4 (WinRAR)
#   52 61 72 21 1A 07 01 00 = RAR5 (WinRAR)
# Retorna: "ZIP", "GZIP", "RAR4", "RAR5" ou "UNKNOWN"
function Get-GzFileFormat {
    param([string]$Path)
    try {
        # Le so os 8 primeiros bytes (a leitura do arquivo inteiro falhava acima de 2 GB)
        $bytes = New-Object byte[] 8
        $fsMagic = $null
        try {
            $fsMagic = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
            $lidos = 0
            while ($lidos -lt 8) {
                $n = $fsMagic.Read($bytes, $lidos, (8 - $lidos))
                if ($n -le 0) { break }
                $lidos += $n
            }
        } finally {
            if ($fsMagic) { $fsMagic.Dispose() }
        }
        if ($bytes[0] -eq 0x50 -and $bytes[1] -eq 0x4B) { return "ZIP" }
        if ($bytes[0] -eq 0x1F -and $bytes[1] -eq 0x8B) { return "GZIP" }
        if ($bytes[0] -eq 0x52 -and $bytes[1] -eq 0x61 -and $bytes[2] -eq 0x72 -and $bytes[3] -eq 0x21 -and $bytes[4] -eq 0x1A -and $bytes[5] -eq 0x07) {
            if ($bytes[6] -eq 0x01) { return "RAR5" }
            return "RAR4"
        }
    } catch {}
    return "UNKNOWN"
}

# Localiza o executavel do WinRAR (rar.exe preferido; unrar.exe como fallback)
function Find-WinRarExe {
    $candidates = @(
        "C:\Program Files\WinRAR\rar.exe",
        "C:\Program Files\WinRAR\unrar.exe",
        "C:\Program Files (x86)\WinRAR\rar.exe",
        "C:\Program Files (x86)\WinRAR\unrar.exe"
    )
    foreach ($c in $candidates) { if (Test-Path $c) { return $c } }
    # Tenta via PATH do sistema (PS 5.1 compativel - sem operador ?.)
    try {
        # .Path (PS 3+); .Source so existe a partir do PS 5
        $cmd = Get-Command "rar.exe" -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and $cmd.Path -and (Test-Path $cmd.Path)) { return $cmd.Path }
        $cmd = Get-Command "unrar.exe" -ErrorAction SilentlyContinue
        if ($null -ne $cmd -and $cmd.Path -and (Test-Path $cmd.Path)) { return $cmd.Path }
    } catch {}
    return $null
}

# Extrai o primeiro arquivo .fbk de dentro de um RAR para $DestDir.
# Retorna o caminho completo do .fbk extraido, ou lanca excecao se falhar.
# Usa ProcessStartInfo (sem console) para ser compativel com execucao como servico Windows.
function Expand-RarArchive {
    param(
        [string]$RarPath,
        [string]$DestDir
    )
    $rarExe = Find-WinRarExe
    if ([string]::IsNullOrWhiteSpace($rarExe)) {
        throw "WinRAR nao encontrado no sistema. Instale o WinRAR para que arquivos RAR possam ser extraidos pela auditoria FIBS."
    }
    # 'e' = extrai sem estrutura de pastas, -y = sim para tudo, filtra apenas *.fbk
    $args = "e -y `"$RarPath`" *.fbk `"$DestDir\`""
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $rarExe
    $psi.Arguments = $args
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError  = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow  = $true
    $p = [System.Diagnostics.Process]::Start($psi)
    $outTask = Start-StreamReadToEnd -Reader $p.StandardOutput
    $errTask = Start-StreamReadToEnd -Reader $p.StandardError
    $finished = $p.WaitForExit(120000) # 2 minutos max para extrair
    if (-not $finished) { try { $p.Kill() } catch {}; $p.WaitForExit() }
    $exitCode = $p.ExitCode
    $p.Dispose()
    if (-not $finished) {
        throw "WinRAR excedeu 2 minutos ao extrair '$RarPath'. Operacao cancelada."
    }
    if ($exitCode -ne 0) {
        $errOut = $(try { Complete-StreamReadToEnd -TaskOrState $errTask } catch { "" })
        throw "WinRAR retornou codigo $exitCode ao extrair '$RarPath'. $errOut".Trim()
    }
    $extracted = Get-ChildItem -Path $DestDir -Filter "*.fbk" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } | Select-Object -First 1
    if ($null -eq $extracted) {
        throw "Nenhum arquivo .fbk encontrado dentro de '$RarPath' apos extracao pelo WinRAR."
    }
    return $extracted.FullName
}

function Test-BackupGzIntegrity {
    param(
        [string]$GzPath,
        [string]$ExpectedEntryName,
        [long]$ExpectedSize,
        [string]$ExpectedSha256
    )
    $zip = $null
    $rarTempDir = $null
    try {
        try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue } catch {}
        try { Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue } catch {}

        $fmt = Get-GzFileFormat -Path $GzPath

        if ($fmt -eq "ZIP") {
            if ($null -eq ("System.IO.Compression.ZipFile" -as [type]) -and $null -ne (Find-7zExe)) {
                $m7 = Get-ZipEntrySha256Via7z -ArchivePath $GzPath -EntryName $ExpectedEntryName
                if ($null -eq $m7) {
                    return @{ Ok = $false; Reason = "Falha ao ler o GZ (ZIP) pelo 7-Zip." }
                }
                if ($m7.BytesRead -ne $ExpectedSize) {
                    return @{ Ok = $false; Reason = "Tamanho descompactado divergente: GZ diz $($m7.BytesRead) bytes, o .fbk tinha $ExpectedSize bytes." }
                }
                if ($m7.Hash -ne $ExpectedSha256) {
                    return @{ Ok = $false; Reason = "SHA-256 do conteudo descompactado nao confere com o .fbk original (corrupcao silenciosa)." }
                }
                return @{ Ok = $true; Reason = "Conteudo conferido por SHA-256 (formato ZIP via 7-Zip)." }
            }
            # Formato padrao do FIBS: ZIP com extensao .GZ
            $zip = [System.IO.Compression.ZipFile]::OpenRead($GzPath)
            $entry = $zip.Entries | Where-Object { $_.Name -eq $ExpectedEntryName } | Select-Object -First 1
            if ($null -eq $entry) {
                return @{ Ok = $false; Reason = "A entrada '$ExpectedEntryName' nao existe dentro do GZ (ZIP)." }
            }
            if ($entry.Length -ne $ExpectedSize) {
                return @{ Ok = $false; Reason = "Tamanho descompactado divergente: GZ diz $($entry.Length) bytes, o .fbk tinha $ExpectedSize bytes." }
            }
            $stream = $entry.Open()
            $metrics = $null
            try { $metrics = Get-Sha256OfStreamWithMetrics -Stream $stream }
            finally { $stream.Close() }
            if ($null -eq $metrics) {
                return @{ Ok = $false; Reason = "Falha ao ler o stream de descompactacao do GZ." }
            }
            if ($metrics.BytesRead -ne $ExpectedSize) {
                return @{ Ok = $false; Reason = "Leitura do GZ incompleta (stream truncado): leu $($metrics.BytesRead) bytes de $ExpectedSize bytes esperados." }
            }
            if ($metrics.Hash -ne $ExpectedSha256) {
                return @{ Ok = $false; Reason = "SHA-256 do conteudo descompactado nao confere com o .fbk original (corrupcao silenciosa)." }
            }
            return @{ Ok = $true; Reason = "Conteudo conferido por SHA-256 (formato ZIP)." }

        } elseif ($fmt -eq "GZIP") {
            # Formato GZIP nativo (gerado por ferramenta externa ao FIBS)
            $fsIn  = [System.IO.File]::OpenRead($GzPath)
            $gzip  = New-Object System.IO.Compression.GZipStream($fsIn, [System.IO.Compression.CompressionMode]::Decompress)
            $metrics = $null
            try { $metrics = Get-Sha256OfStreamWithMetrics -Stream $gzip }
            finally { $gzip.Close(); $fsIn.Close() }
            if ($null -eq $metrics) {
                return @{ Ok = $false; Reason = "Falha ao ler o stream de descompactacao GZIP nativo." }
            }
            if ($metrics.BytesRead -ne $ExpectedSize) {
                return @{ Ok = $false; Reason = "Leitura do GZIP incompleta (stream truncado): leu $($metrics.BytesRead) bytes de $ExpectedSize bytes esperados." }
            }
            if ($metrics.Hash -ne $ExpectedSha256) {
                return @{ Ok = $false; Reason = "SHA-256 do conteudo descompactado nao confere com o .fbk original (GZIP nativo, corrupcao silenciosa)." }
            }
            return @{ Ok = $true; Reason = "Conteudo conferido por SHA-256 (formato GZIP nativo)." }

        } elseif ($fmt -eq "RAR4" -or $fmt -eq "RAR5") {
            # Formato RAR (WinRAR) - extrai para temp, confere SHA-256, remove
            $rarTempDir = Join-Path ([System.IO.Path]::GetTempPath()) ("fibs_rar_verif_" + [System.IO.Path]::GetRandomFileName())
            New-Item -ItemType Directory -Path $rarTempDir -Force | Out-Null
            $fbkPath = Expand-RarArchive -RarPath $GzPath -DestDir $rarTempDir
            $extractedSize = (Get-Item $fbkPath).Length
            if ($extractedSize -ne $ExpectedSize) {
                return @{ Ok = $false; Reason = "Tamanho descompactado divergente: RAR extraiu $extractedSize bytes, o .fbk tinha $ExpectedSize bytes." }
            }
            $hash = Get-Sha256OfFile -Path $fbkPath
            if ($hash -ne $ExpectedSha256) {
                return @{ Ok = $false; Reason = "SHA-256 do conteudo extraido nao confere com o .fbk original ($fmt, corrupcao silenciosa)." }
            }
            return @{ Ok = $true; Reason = "Conteudo conferido por SHA-256 (formato $fmt via WinRAR)." }

        } else {
            return @{ Ok = $false; Reason = "Formato do arquivo nao reconhecido (nem ZIP, GZIP nem RAR). Magic bytes invalidos." }
        }
    } catch {
        return @{ Ok = $false; Reason = "Nao foi possivel abrir/ler o GZ: $_" }
    } finally {
        if ($null -ne $zip) { try { $zip.Dispose() } catch {} }
        if (-not [string]::IsNullOrWhiteSpace($rarTempDir) -and (Test-Path $rarTempDir)) {
            Remove-Item $rarTempDir -Recurse -Force -ErrorAction SilentlyContinue
        }
    }
}

function Get-NetworkAuthUserCandidates {
    param([string]$User)
    if ([string]::IsNullOrWhiteSpace($User)) { return @() }
    $cands = @($User)
    try {
        if ($User -notmatch '[\\@]') {
            $csDom = Get-WmiObject Win32_ComputerSystem -ErrorAction SilentlyContinue
            if ($null -ne $csDom -and $csDom.PartOfDomain -and -not [string]::IsNullOrWhiteSpace($csDom.Domain)) {
                $domCurto = ($csDom.Domain -split '\.')[0]
                if (-not [string]::IsNullOrWhiteSpace($domCurto)) {
                    $cands += "$domCurto\$User"
                }
            }
        }
    } catch {}
    return $cands
}

function Get-MaxBackupNumberInFolder {
    param(
        [string]$Directory,
        [string]$Prefix,
        [string]$NetworkUser = "",
        [string]$NetworkPassword = ""
    )
    if ([string]::IsNullOrWhiteSpace($Directory)) { return -1 }
    if ([string]::IsNullOrWhiteSpace($Prefix)) { $Prefix = "BKP_SISMOTEL" }
    $dirClean = $Directory.Trim().Trim('"', "'").TrimEnd('\', '/')
    if ([string]::IsNullOrWhiteSpace($dirClean)) { return -1 }

    $escapedPfx = [regex]::Escape($Prefix)
    $maxNum = -1

    # 1. Tenta leitura direta (destinos locais ou UNC ja acessivel para a conta atual)
    $openedDirect = $false
    try {
        if (Test-Path $dirClean) {
            $openedDirect = $true
            $files = @(Get-ChildItem -Path $dirClean -Filter "$Prefix-*.*" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })
            foreach ($f in $files) {
                if ($f.Name -match "^${escapedPfx}-(\d+)\.(zip|gz|rar|fbk)$") {
                    $num = [int]$matches[1]
                    if ($num -gt $maxNum) { $maxNum = $num }
                }
            }
            return $maxNum
        }
    } catch {}

    # 2. Se for compartilhamento UNC (\\servidor\pasta) que exige credencial de rede (LogonUser),
    # abre sessao temporaria para enxergar o maior arquivo existente (evita voltar para -0000.GZ
    # e sobrescrever o backup 0000 quando backup_sequence.json foi resetado ou corrompido).
    if (-not $openedDirect -and $dirClean.StartsWith("\\")) {
        $uCred = $NetworkUser
        $pCred = $NetworkPassword
        if ([string]::IsNullOrWhiteSpace($uCred)) {
            try {
                $tasksCfg = if ($null -ne $global:configData -and $null -ne $global:configData.Tasks) { $global:configData.Tasks } else { $null }
                $foundCred = Get-NetworkCredentialForDestination -Destination $dirClean -Tasks $tasksCfg
                if ($null -ne $foundCred -and -not [string]::IsNullOrWhiteSpace($foundCred.User)) {
                    $uCred = $foundCred.User
                    $pCred = "$($foundCred.Password)"
                }
            } catch {}
        }
        if (-not [string]::IsNullOrWhiteSpace($uCred)) {
            foreach ($uTry in @(Get-NetworkAuthUserCandidates -User $uCred)) {
                $netSeqSess = $null
                try {
                    $netSeqSess = Enter-NetworkCredential -UNCPath $dirClean -User $uTry -Password "$pCred"
                    if (-not $netSeqSess.Ok) { continue }
                    if (Test-Path $dirClean) {
                        $files = @(Get-ChildItem -Path $dirClean -Filter "$Prefix-*.*" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })
                        foreach ($f in $files) {
                            if ($f.Name -match "^${escapedPfx}-(\d+)\.(zip|gz|rar|fbk)$") {
                                $num = [int]$matches[1]
                                if ($num -gt $maxNum) { $maxNum = $num }
                            }
                        }
                        break
                    }
                } catch {
                } finally {
                    Exit-NetworkCredential $netSeqSess
                }
            }
        }
    }

    return $maxNum
}

# Funcao de Gestao da Numeracao Sequencial Limpa (ex: BKP_SISMOTEL-0000.GZ)
function Get-NextBackupSequenceNumber {
    param (
        [string]$Prefix,
        [string[]]$DestinationPaths,
        [int]$ConfiguredNextNumber = 0,
        [string]$SequenceFilePath,
        [string]$NetworkUser = "",
        [string]$NetworkPassword = ""
    )
    if ([string]::IsNullOrWhiteSpace($Prefix)) { $Prefix = "BKP_SISMOTEL" }

    $seqData = @{}
    if (Test-Path $SequenceFilePath) {
        try {
            $raw = Read-JsonStateSafe -Path $SequenceFilePath
            if ($null -ne $raw) {
                foreach ($prop in $raw.psobject.Properties) {
                    $seqData[$prop.Name] = [int]$prop.Value
                }
            }
        } catch {}
    }

    # Procura maior numero nos arquivos das pastas de destino
    $maxFound = -1
    if ($null -ne $DestinationPaths) {
        foreach ($dest in $DestinationPaths) {
            if ([string]::IsNullOrWhiteSpace($dest)) { continue }
            $resolved = Resolve-MappedDrivePath $dest
            $dirMax = Get-MaxBackupNumberInFolder -Directory $resolved -Prefix $Prefix -NetworkUser $NetworkUser -NetworkPassword $NetworkPassword
            if ($dirMax -gt $maxFound) { $maxFound = $dirMax }
            if (Test-Path $resolved) {
                try {
                    $files = Get-ChildItem -Path $resolved -Filter "$Prefix-*.*" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer }
                    foreach ($f in $files) {
                        if ($f.Name -match "^$([regex]::Escape($Prefix))-(\d+)\.(zip|gz|rar|fbk)$") {
                            $num = [int]$matches[1]
                            if ($num -gt $maxFound) { $maxFound = $num }
                        }
                    }
                } catch {}
            }
        }
    }

    $currentSeq = -1
    if ($seqData.ContainsKey($Prefix)) {
        $currentSeq = [int]$seqData[$Prefix]
    }

    $candidate = $ConfiguredNextNumber
    if ($candidate -lt 0) { $candidate = 0 }

    if ($currentSeq -ge 0 -and $currentSeq -gt $candidate) {
        $candidate = $currentSeq
    }

    if ($maxFound -ge 0 -and $maxFound -ge $candidate) {
        $candidate = $maxFound + 1
    }

    # O numero so e gravado como consumido quando o backup termina com sucesso
    # (Save-BackupSequenceNumber). Rotinas que falham nao "queimam" numeros.
    return $candidate
}

function Save-BackupSequenceNumber {
    param([string]$Prefix, [int]$UsedNumber, [string]$SequenceFilePath)
    try {
        Invoke-WithMecLock -Name "State" -Script {
            $seqData = @{}
            if (Test-Path $SequenceFilePath) {
                $raw = Read-JsonStateSafe -Path $SequenceFilePath
                if ($null -eq $raw) {
                    Log-Message "Auto-reparo: arquivo de sequencia '$SequenceFilePath' estava corrompido (queda de energia) e foi reconstruido automaticamente."
                }
                if ($null -ne $raw) {
                    foreach ($prop in $raw.psobject.Properties) {
                        $vSeq = 0
                        if ([int]::TryParse("$($prop.Value)", [ref]$vSeq)) { $seqData[$prop.Name] = $vSeq }
                    }
                }
            }
            $next = $UsedNumber + 1
            if (-not $seqData.ContainsKey($Prefix) -or [int]$seqData[$Prefix] -lt $next) {
                $seqData[$Prefix] = $next
            }
            Save-JsonState -Path $SequenceFilePath -Data $seqData
        }
    } catch {
        Log-Message "Aviso ao gravar a sequencia de backups: $_"
    }
}

# Politica de retencao: mantem os $Keep arquivos mais recentes do prefixo na pasta.
# Usada nos destinos configurados, no destino alternativo e no fail-safe (antes o
# fail-safe nao tinha retencao e enchia o disco do banco de dados).
# Backups do prefixo na pasta, do mais recente para o mais antigo. Outros prefixos e
# arquivos que nao sao backup nunca entram na lista (nunca sao apagados).
function Get-PrefixBackupFiles {
    param([string]$Directory, [string]$Prefix)
    $escapedPrefix = [regex]::Escape($Prefix)
    return @(Get-ChildItem -Path $Directory -ErrorAction SilentlyContinue | Where-Object {
        -not $_.PSIsContainer -and ($_.Name -match "^${escapedPrefix}[-_]\d{4,}\.(GZ|zip)$" -or $_.Name -match "^${escapedPrefix}[-_]\d{8}_\d{6}\.(GZ|zip)$")
    } | Sort-Object LastWriteTime -Descending)
}

function Invoke-RetentionPolicy {
    param([string]$Directory, [string]$Prefix, [int]$Keep)
    if ($Keep -lt 1) { $Keep = 1 }
    try {
        Log-Message "Aplicando politica de retencao em $Directory (Manter ultimos $Keep backups do prefixo '$Prefix')..."
        $backupFiles = @(Get-PrefixBackupFiles -Directory $Directory -Prefix $Prefix)

        if ($backupFiles.Count -gt $Keep) {
            foreach ($oldFile in @($backupFiles | Select-Object -Skip $Keep)) {
                Log-Message "Excluindo backup excedente antigo: $($oldFile.Name)"
                Remove-Item $oldFile.FullName -Force -ErrorAction SilentlyContinue
            }
        }
    } catch {
        Log-Message "Aviso na politica de retencao em $($Directory): $_"
    }
}

# ==============================================================================
# MODULO DE TELEMETRIA E NOTIFICACOES POR E-MAIL (SMTP ENTERPRISE 24/7)
# ==============================================================================

# ==============================================================================
# MODULO DE TELEMETRIA E NOTIFICACOES POR E-MAIL (SMTP ENTERPRISE 24/7)
# ==============================================================================

function Format-DurationText([TimeSpan]$ts) {
    if ($ts.TotalHours -ge 1) {
        return ("{0:D2}h {1:D2}m {2:D2}s" -f [int][Math]::Floor($ts.TotalHours), $ts.Minutes, $ts.Seconds)
    } elseif ($ts.TotalMinutes -ge 1) {
        return ("{0}m {1:D2}s" -f $ts.Minutes, $ts.Seconds)
    } else {
        return ("{0}s" -f $ts.Seconds)
    }
}

function Get-BestBannerPath([string]$preferredType) {
    $assetsDir = Join-Path $scriptDir "assets"
    $candidates = @()
    
    if ($preferredType -eq "OK") {
        $candidates += Join-Path $assetsDir "mec_banner_ok.png"
        $candidates += Join-Path $scriptDir "mec_banner_ok.png"
    } elseif ($preferredType -eq "ALERT") {
        $candidates += Join-Path $assetsDir "mec_banner_alert.png"
        $candidates += Join-Path $scriptDir "mec_banner_alert.png"
    } elseif ($preferredType -eq "WARNING") {
        $candidates += Join-Path $assetsDir "mec_banner_warning.png"
        $candidates += Join-Path $scriptDir "mec_banner_warning.png"
        $candidates += Join-Path $assetsDir "mec_banner_alert.png"
        $candidates += Join-Path $scriptDir "mec_banner_alert.png"
    } elseif ($preferredType -eq "AUDIT") {
        $candidates += Join-Path $assetsDir "mec_banner_audit.png"
        $candidates += Join-Path $scriptDir "mec_banner_audit.png"
        $candidates += Join-Path $assetsDir "mec_banner_alert.png"
        $candidates += Join-Path $scriptDir "mec_banner_alert.png"
    } elseif ($preferredType -eq "AVISO" -or $preferredType -eq "DISCOS" -or $preferredType -eq "ENERGIA") {
        # v2.2.79: faixas proprias (antes o aviso de configuracao saia com "ALERTA DE REDE")
        $arq = "mec_banner_" + $preferredType.ToLower() + ".png"
        $candidates += Join-Path $assetsDir $arq
        $candidates += Join-Path $scriptDir $arq
        $candidates += Join-Path $assetsDir "mec_banner_audit.png"
        $candidates += Join-Path $scriptDir "mec_banner_audit.png"
    }
    
    $candidates += Join-Path $assetsDir "banner_mec_dark.png"
    $candidates += Join-Path $scriptDir "banner_mec_dark.png"
    $candidates += Join-Path $assetsDir "logo_header_dark.png"
    $candidates += Join-Path $scriptDir "logo_header_dark.png"

    foreach ($cand in $candidates) {
        if (Test-Path $cand) { return $cand }
    }
    return $null
}

function Get-RemoteBadgesHtml([string]$anyDeskId, [string]$teamViewerId) {
    $adClean = "$anyDeskId".Trim()
    $adBadge = if (-not [string]::IsNullOrWhiteSpace($adClean) -and $adClean -notmatch '(?i)^n(.|&atilde;)o\s+(configurado|informado)$') {
        "<span style='background-color:#064e3b; color:#34d399; padding:5px 12px; border-radius:4px; font-family:Consolas,monospace; font-weight:800; font-size:15px; border:1px solid #059669; display:inline-block; letter-spacing:0.5px;'>$(ConvertTo-HtmlSafe $adClean)</span>"
    } else {
        "<span style='color:#94a3b8; font-style:italic; font-size:13.5px;'>N&atilde;o informado</span>"
    }
    
    $tvClean = "$teamViewerId".Trim()
    $tvBadge = if (-not [string]::IsNullOrWhiteSpace($tvClean) -and $tvClean -notmatch '(?i)^n(.|&atilde;)o\s+(configurado|informado)$') {
        "<span style='background-color:#1e3a8a; color:#93c5fd; padding:5px 12px; border-radius:4px; font-family:Consolas,monospace; font-weight:700; font-size:14.5px; border:1px solid #2563eb; display:inline-block; letter-spacing:0.5px;'>$(ConvertTo-HtmlSafe $tvClean)</span>"
    } else {
        "<span style='color:#94a3b8; font-style:italic; font-size:13.5px;'>N&atilde;o informado</span>"
    }
    
    return (New-Object PSObject -Property @{ AnyDesk = $adBadge; TeamViewer = $tvBadge })
}

# Credenciais do Firebird por variavel de ambiente (suportado pelo cliente Firebird
# 2.5+): gbak/gfix/gstat deixam de receber -password na linha de comando.
function Get-FirebirdEnvironment {
    param([string]$User, [string]$Password)
    return @{ ISC_USER = $User; ISC_PASSWORD = $Password }
}

# ------------------------------------------------------------------------------
# v2.2.61: E-MAILS CLAROS, SEM FLOOD E FORA DO SPAM
# ------------------------------------------------------------------------------
# Parte text/plain gerada do HTML: filtros anti-spam pontuam mensagens so-HTML.
function ConvertTo-MailPlainText {
    param([string]$Html)
    if ([string]::IsNullOrEmpty($Html)) { return "" }
    $t = $Html
    $t = [regex]::Replace($t, '(?is)<(style|script|head|title)[^>]*>.*?</\1>', '')
    $t = [regex]::Replace($t, '(?is)<!--.*?-->', '')
    $t = [regex]::Replace($t, '(?i)<br\s*/?>', "`n")
    $t = [regex]::Replace($t, '(?i)</(p|div|tr|li|h[1-6]|table)>', "`n")
    $t = [regex]::Replace($t, '(?i)<li[^>]*>', '- ')
    $t = [regex]::Replace($t, '(?i)</td>', ' ')
    $t = [regex]::Replace($t, '<[^>]+>', '')
    $t = [System.Net.WebUtility]::HtmlDecode($t)
    $linhas = @()
    $ultimaVazia = $true
    foreach ($l in ($t -split "`r?`n")) {
        $x = [regex]::Replace($l, '[ \t\u00a0]+', ' ').Trim()
        if ($x.Length -gt 0) { $linhas += $x; $ultimaVazia = $false }
        elseif (-not $ultimaVazia) { $linhas += ""; $ultimaVazia = $true }
    }
    return (($linhas -join "`r`n").Trim())
}

function Get-MailDomainOf {
    param([string]$Address)
    $a = "$Address".Trim().TrimEnd('>')
    $i = $a.LastIndexOf('@')
    if ($i -lt 0 -or $i -ge $a.Length - 1) { return "" }
    return $a.Substring($i + 1).Trim().ToLowerInvariant()
}

# Cabecalhos de e-mail automatico + parte texto. Chamar DEPOIS de adicionar a parte
# HTML: o texto entra na posicao 0 (multipart/alternative: o ultimo e o preferido).
function Add-MecMailDeliverability {
    param([System.Net.Mail.MailMessage]$Mail, [string]$Sender, [string]$HtmlBody, [string]$PlainText = "")
    if ($null -eq $Mail) { return }
    try {
        $dom = Get-MailDomainOf -Address $Sender
        if ([string]::IsNullOrEmpty($dom)) { $dom = "mecshield.local" }
        $Mail.Headers["Message-ID"] = ("<{0}.{1}@{2}>" -f (Get-Date -Format "yyyyMMddHHmmss"), [Guid]::NewGuid().ToString("N"), $dom)
        $Mail.Headers["Auto-Submitted"] = "auto-generated"
        $Mail.Headers["X-Auto-Response-Suppress"] = "All"
        $Mail.Headers["X-Mailer"] = "MEC Shield $($script:EngineVersion)"
    } catch {}
    try {
        if ([string]::IsNullOrWhiteSpace($PlainText)) { $PlainText = ConvertTo-MailPlainText -Html $HtmlBody }
        if (-not [string]::IsNullOrWhiteSpace($PlainText)) {
            $txt = [System.Net.Mail.AlternateView]::CreateAlternateViewFromString($PlainText, [System.Text.Encoding]::UTF8, "text/plain")
            $Mail.AlternateViews.Insert(0, $txt)
        }
    } catch {}
}

# Limite global por servidor (todas as tarefas e tipos somados): no maximo N e-mails
# em 24h (padrao 4, Preferences.MaxEmailsPerDay). O 1o alerta de uma falha real nova,
# o "Resolvido" e as boas-vindas passam sempre (-Essential).
function Get-MailBudgetFile { return (Join-Path $scriptDir "email_limite.json") }

function Get-MailDailyLimit {
    $lim = 4
    try {
        if ($null -ne $global:configData -and $null -ne $global:configData.Preferences -and [int]$global:configData.Preferences.MaxEmailsPerDay -gt 0) {
            $lim = [int]$global:configData.Preferences.MaxEmailsPerDay
        }
    } catch {}
    return $lim
}

function Get-MailBudgetState {
    $st = (New-Object PSObject -Property @{ Envios = @(); Suprimidos = 0 })
    $f = Get-MailBudgetFile
    try {
        if (Test-Path $f) {
            $raw = Read-JsonStateSafe -Path $f; if ($null -eq $raw) { $raw = New-Object PSObject }
            $agora = Get-Date
            $validos = @()
            foreach ($e in @($raw.Envios)) {
                try {
                    $dt = [DateTime]::Parse("$e")
                    if ($dt -gt $agora.AddHours(-24) -and $dt -le $agora.AddMinutes(5)) { $validos += "$e" }
                } catch {}
            }
            $st.Envios = $validos
            if ($null -ne $raw.Suprimidos) { $st.Suprimidos = [int]$raw.Suprimidos }
        }
    } catch {}
    return $st
}

function Test-MailBudget {
    return (@((Get-MailBudgetState).Envios).Count -lt (Get-MailDailyLimit))
}

function Register-MailBudget {
    param([switch]$Sent, [switch]$Suppressed)
    $f = Get-MailBudgetFile
    try {
        Invoke-WithMecLock -Name "MailBudget" -Script {
            $st = Get-MailBudgetState
            $envios = @($st.Envios)
            $sup = [int]$st.Suprimidos
            if ($Sent) { $envios += (Get-Date).ToString("o"); $sup = 0 }
            if ($Suppressed) { $sup++ }
            Save-JsonState -Path $f -Data @{ Envios = $envios; Suprimidos = $sup } -Depth 3
        }
    } catch { Log-Message "Aviso: nao foi possivel registrar o limite diario de e-mails: $_" }
}

# Escada de avisos de hardware (backup SALVO, disco/memoria instavel):
# 1o na hora, 2o apos 3 dias, 3o apos mais 7 dias, depois silencio (lembrete a cada 30 dias).
function Get-HardwareWarningDue {
    param([int]$Sent, $LastWarning, [datetime]$Now = (Get-Date))
    if ($Sent -le 0) { return $true }
    if ($null -eq $LastWarning -or [string]::IsNullOrWhiteSpace("$LastWarning")) { return $true }
    try { $dias = ($Now - [DateTime]::Parse("$LastWarning")).TotalDays } catch { return $true }
    if ($dias -lt 0) { return $false }
    $prazo = if ($Sent -eq 1) { 3 } elseif ($Sent -eq 2) { 7 } else { 30 }
    return ($dias -ge $prazo)
}

# Aviso PREVENTIVO de disco (v2.2.79, auditoria diaria + CrystalDiskInfo): no maximo
# 2 e-mails por problema (1o na hora, ultimo lembrete apos 7 dias) e depois silencio.
# So volta a avisar se PIORAR: gravidade subiu (ATENCAO -> CRITICO) ou os setores com
# defeito cresceram 10 ou mais desde o ultimo e-mail. Severity: 1 = atencao, 2 = critico.
function Get-PreventiveDiskDecision {
    param([int]$Sent, $LastWarning, [int]$Severity, [long]$Sectors = -1, [int]$LastSeverity = 0, [long]$LastSectors = -1, [datetime]$Now = (Get-Date), [long]$WorsenStep = 10)
    $piorou = $false
    if ($Sent -gt 0) {
        if ($Severity -gt $LastSeverity) { $piorou = $true }
        elseif ($Sectors -ge 0 -and $LastSectors -ge 0 -and $Sectors -ge ($LastSectors + $WorsenStep)) { $piorou = $true }
    }
    if ($Sent -le 0 -or $piorou) {
        return (New-Object PSObject -Property @{ Send = $true; Order = 1; Worsened = $piorou })
    }
    if ($Sent -eq 1) {
        $dias = 999
        try { if (-not [string]::IsNullOrWhiteSpace("$LastWarning")) { $dias = ($Now - [DateTime]::Parse("$LastWarning")).TotalDays } } catch {}
        if ($dias -ge 7) { return (New-Object PSObject -Property @{ Send = $true; Order = 2; Worsened = $false }) }
    }
    return (New-Object PSObject -Property @{ Send = $false; Order = 0; Worsened = $false })
}

# Escada de alertas de falha real (backup NAO salvo): 1o imediato, 2o apos o cooldown
# (12h), depois 1 por dia enquanto continuar.
function Get-FailureAlertIntervalHours {
    param([int]$Sent, [int]$CooldownHours = 12)
    if ($Sent -le 0) { return 0 }
    if ($Sent -eq 1) { return $CooldownHours }
    return [Math]::Max(24, $CooldownHours)
}

function Format-ElapsedPt {
    param([TimeSpan]$Span)
    if ($Span.TotalHours -lt 1) { return "$([int][Math]::Max(1, [Math]::Floor($Span.TotalMinutes))) min" }
    if ($Span.TotalHours -lt 48) { return "$([int][Math]::Floor($Span.TotalHours)) h" }
    return "$([int][Math]::Floor($Span.TotalDays)) dias"
}

# Ultimo backup valido (sequencia normal do prefixo) nos destinos LOCAIS da tarefa.
function Get-LastGoodBackupText {
    param([string]$Prefix, [string[]]$Destinations)
    if ([string]::IsNullOrWhiteSpace($Prefix)) { return "" }
    $melhor = $null
    foreach ($d in @($Destinations)) {
        if ([string]::IsNullOrWhiteSpace($d) -or $d.StartsWith("\\")) { continue }
        try {
            if (-not (Test-Path $d)) { continue }
            $f = @(Get-PrefixBackupFiles -Directory $d -Prefix $Prefix) | Select-Object -First 1
            if ($null -ne $f -and ($null -eq $melhor -or $f.LastWriteTime -gt $melhor.LastWriteTime)) { $melhor = $f }
        } catch {}
    }
    if ($null -eq $melhor) { return "" }
    $hoje = (Get-Date).Date
    $quando = if ($melhor.LastWriteTime.Date -eq $hoje) { "hoje " + $melhor.LastWriteTime.ToString("HH:mm") }
              elseif ($melhor.LastWriteTime.Date -eq $hoje.AddDays(-1)) { "ontem " + $melhor.LastWriteTime.ToString("HH:mm") }
              else { $melhor.LastWriteTime.ToString("dd/MM/yyyy HH:mm") }
    return "$quando - $($melhor.Name) ($([math]::Round($melhor.Length / 1MB, 1)) MB) em $(Split-Path $melhor.FullName -Parent)"
}

# Algum disco das pastas informadas com SMART acusando falha? (piora = reinicia a escada)
function Test-AnySmartFailure {
    param([string[]]$Paths)
    try {
        $map = Get-SmartPredictFailureMap
        foreach ($p in @($Paths)) {
            if ([string]::IsNullOrWhiteSpace($p) -or $p.StartsWith("\\")) { continue }
            $d = Get-PhysicalDiskOfPath -Path ([System.IO.Path]::GetPathRoot($p))
            if ($null -ne $d -and (Test-SmartPredictFailure -Disk $d -Map $map) -eq $true) { return $true }
        }
    } catch {}
    return $false
}

# Funcao de Envio de Notificacao por E-mail (SMTP)
# Envio de e-mail com retentativas. O resultado sai em $global:mailSent.
# Isso importa porque os cooldowns anti-flood (12h para falha, prazo do monitor para
# destino ausente) so podem ser armados APOS um envio confirmado: armar antes fazia um
# alerta perdido por queda momentanea de internet silenciar o proximo aviso por horas,
# justamente no cenario em que o cliente mais precisa ser avisado.
function Send-MailWithRetry {
    param(
        [System.Net.Mail.MailMessage]$Mail,
        [string]$SmtpServer,
        [int]$Port,
        [bool]$UseSsl,
        $Pref,
        [int]$Attempts = 3,
        [switch]$Essential
    )
    # IMPORTANTE: o resultado sai por $global:mailSent, NAO pelo valor de retorno
    # (padrao mantido por compatibilidade com os chamadores).
    $global:mailSent = $false
    $global:mailSuppressedByBudget = $false

    # Limite global por servidor (v2.2.61). Suprimido = nao entregue: o chamador nao arma
    # cooldown e a proxima rotina tenta de novo quando a janela de 24h liberar.
    if (-not $Essential -and -not (Test-MailBudget)) {
        $global:mailSuppressedByBudget = $true
        Register-MailBudget -Suppressed
        Log-Message "LIMITE DIARIO DE E-MAILS: este servidor ja enviou $(Get-MailDailyLimit) e-mail(s) nas ultimas 24h. Aviso '$($Mail.Subject)' suprimido para nao lotar a caixa de entrada (a proxima rotina tenta de novo)."
        return
    }

    # Anti-spam: remetente de dominio diferente do usuario SMTP reprova no DMARC do
    # provedor do destinatario (vai para o lixo eletronico).
    try {
        $domFrom = Get-MailDomainOf -Address "$($Mail.From.Address)"
        $domUser = Get-MailDomainOf -Address "$($Pref.SmtpUser)"
        if ($domFrom -and $domUser -and $domFrom -ne $domUser) {
            Log-Message "Aviso anti-spam: o remetente ($($Mail.From.Address)) e de dominio diferente do usuario SMTP ($($Pref.SmtpUser)). Provedores com DMARC podem mandar o e-mail para o SPAM; use um remetente @$domUser."
        }
    } catch {}

    # webmail.mectelecom.com.br apresenta o certificado *.hostgator.com.br (nome nao
    # confere). mail.mectelecom.com.br e o nome oficial do cPanel e tem certificado
    # *.mectelecom.com.br valido na 587. Configs antigos seguem funcionando sem editar.
    if ("$SmtpServer".Trim() -ieq "webmail.mectelecom.com.br") { $SmtpServer = "mail.mectelecom.com.br" }

    $smtpPassword = $null
    if (-not [string]::IsNullOrWhiteSpace($Pref.SmtpUser) -and -not [string]::IsNullOrWhiteSpace($Pref.SmtpPass)) {
        $smtpPassword = Unprotect-String $Pref.SmtpPass
        if ($null -eq $smtpPassword) {
            Log-Message "ERRO: a senha SMTP criptografada (DPAPI) nao pode ser aberta neste servidor. Redigite a senha em Preferencias. E-mail nao enviado."
            return
        }
    }

    # TLS: com usuario/senha, a conexao na porta 587 sempre tenta STARTTLS, para a
    # senha nao trafegar em texto puro. So cai para texto puro se o servidor declarar
    # que NAO suporta TLS (nao por erro de certificado).
    $useTls = $UseSsl -or ($Port -eq 587 -and $null -ne $smtpPassword)
    # Certificado invalido e tolerado por padrao para evitar falha em relays locais/webmail
    # e apenas durante este envio -- antes a validacao ficava desligada no processo
    # inteiro, inclusive para o download do LiveUpdate.
    $allowInvalidCert = $true
    if ($null -ne $Pref.SmtpAllowInvalidCertificate) {
        $allowInvalidCert = [bool]$Pref.SmtpAllowInvalidCertificate
    }
    $previousCallback = [System.Net.ServicePointManager]::ServerCertificateValidationCallback

    try {
        [System.Net.ServicePointManager]::SecurityProtocol = `
            [System.Net.ServicePointManager]::SecurityProtocol `
            -bor [System.Net.SecurityProtocolType]::Tls12 `
            -bor [System.Net.SecurityProtocolType]::Tls11
    } catch {}
    try {
        [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072 -bor 768
    } catch {}

    try {
        if ($allowInvalidCert) {
            [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
        }
        for ($try = 1; $try -le $Attempts; $try++) {
            $smtp = $null
            try {
                $smtp = New-Object System.Net.Mail.SmtpClient($SmtpServer, $Port)
                $smtp.EnableSsl = $useTls
                $smtp.DeliveryMethod = [System.Net.Mail.SmtpDeliveryMethod]::Network
                $smtp.UseDefaultCredentials = $false
                if ($null -ne $smtpPassword) {
                    $smtp.Credentials = New-Object System.Net.NetworkCredential($Pref.SmtpUser, $smtpPassword)
                }
                $smtp.Timeout = 25000
                $smtp.Send($Mail)
                $global:mailSent = $true
                Register-MailBudget -Sent
                return
            } catch {
                $inner = if ($_.Exception -and $_.Exception.InnerException) { $_.Exception.InnerException.Message } else { $_.Exception.Message }
                $semTls = ($useTls -and -not $UseSsl -and ("$($_.Exception.Message) $inner" -match 'secure connections|conex.es seguras|STARTTLS'))
                $certRecusado = (-not $allowInvalidCert -and ("$($_.Exception.Message) $inner" -match 'certificado remoto|remote certificate|RemoteCertificate'))
                if ($certRecusado) {
                    # Config antigo com SmtpAllowInvalidCertificate=false (o painel nao tem essa
                    # opcao). O SMTP da MEC (HostGator) apresenta *.hostgator.com.br, que nao
                    # confere com o nome configurado: sem isto o cliente ficava sem nenhum alerta.
                    Log-Message "Aviso: o certificado do servidor SMTP $SmtpServer nao confere com o nome configurado (config antigo recusava). Enviando aceitando o certificado, como nos demais servidores."
                    $allowInvalidCert = $true
                    [System.Net.ServicePointManager]::ServerCertificateValidationCallback = { $true }
                    $try--
                } elseif ($semTls) {
                    Log-Message "Aviso: o servidor SMTP $SmtpServer nao oferece TLS (STARTTLS). Enviando sem criptografia; recomenda-se um servidor com TLS."
                    $useTls = $false
                    $try--
                } elseif ($try -lt $Attempts) {
                    $espera = 15 * $try
                    Log-Message "Aviso: tentativa $try de envio de e-mail falhou ($inner). Nova tentativa em ${espera}s..."
                    Start-Sleep -Seconds $espera
                } else {
                    Log-Message "ERRO: todas as $Attempts tentativas de envio de e-mail falharam. Ultimo erro: $inner"
                }
            } finally {
                if ($null -ne $smtp) { try { $smtp.Dispose() } catch {} }
            }
        }
    } finally {
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $previousCallback
    }
}

function Test-WithinCooldown {
    param($Timestamp, [double]$Hours)
    if ($null -eq $Timestamp -or [string]::IsNullOrWhiteSpace("$Timestamp")) { return $false }
    try {
        $dt = [DateTime]::Parse("$Timestamp")
        $elapsed = ((Get-Date) - $dt).TotalHours
        return ($elapsed -ge 0 -and $elapsed -lt $Hours)
    } catch { return $false }
}

function New-TaskNotificationState {
    return (New-Object PSObject -Property @{
        InFailureState      = $false
        LastFailureAlert    = $null
        InWarningState      = $false
        LastWarningAlert    = $null
        ConsecutiveFailures = 0
        LastConfigWarning   = $null
        LastHardwareWarning = $null
        # v2.2.61: escadas de aviso
        FailureAlertsSent   = 0
        FailureEpisodeStart = $null
        LastSuccess         = $null
        HwWarningsSent      = 0
        HwLastWarning       = $null
        HwLastEvent         = $null
        HwSmartFail         = $false
        # v2.2.79: aviso preventivo de disco (CrystalDiskInfo), no maximo 2 e-mails por problema
        PrevDiskSent        = 0
        PrevDiskLast        = $null
        PrevDiskSeverity    = 0
        PrevDiskSectors     = -1
        PrevDiskOkSince     = $null
        # v2.2.79: desligamentos inesperados do servidor (mesma escada: no maximo 2 e-mails)
        PwrSent             = 0
        PwrLast             = $null
        PwrSeverity         = 0
        PwrCount            = -1
        PwrOkSince          = $null
        # v2.2.80: aviso preventivo de espaco em disco (no maximo 2 e-mails, so volta se piorar)
        LowSpaceSent        = 0
        LowSpaceLast        = $null
        LowSpaceSeverity    = 0
        LowSpaceMetric      = -1
        LowSpaceOkSince     = $null
    })
}

# backup_state.json = { "Tasks": { "<tarefa>": { ...estado... } } }
# O formato antigo (um unico estado para tudo) e migrado para a tarefa atual.
function Get-TaskNotificationState {
    param([string]$TaskName)
    $stateFile = Join-Path $scriptDir "backup_state.json"
    $state = New-TaskNotificationState
    try {
        if (Test-Path $stateFile) {
            $raw = Read-JsonStateSafe -Path $stateFile
            $src = $null
            if ($null -ne $raw.Tasks -and $null -ne $raw.Tasks.PSObject.Properties[$TaskName]) {
                $src = $raw.Tasks.PSObject.Properties[$TaskName].Value
            } elseif ($null -eq $raw.Tasks -and $null -ne $raw.PSObject.Properties["InFailureState"]) {
                $src = $raw
            }
            if ($null -ne $src) {
                foreach ($p in @($state.PSObject.Properties)) {
                    $prop = $p.Name
                    if ($null -ne $src.PSObject.Properties[$prop]) { $state.PSObject.Properties[$prop].Value = $src.PSObject.Properties[$prop].Value }
                }
            }
        }
    } catch {
        Log-Message "Aviso: estado de notificacoes ilegivel; iniciando estado limpo para '$TaskName'."
    }
    if ($null -eq $state.ConsecutiveFailures) { $state.ConsecutiveFailures = 0 }
    return $state
}

function Save-TaskNotificationState {
    param([string]$TaskName, $State)
    $stateFile = Join-Path $scriptDir "backup_state.json"
    try {
        Invoke-WithMecLock -Name "State" -Script {
            $all = @{}
            if (Test-Path $stateFile) {
                try {
                    $raw = Read-JsonStateSafe -Path $stateFile
                    if ($null -ne $raw.Tasks) {
                        foreach ($p in $raw.Tasks.PSObject.Properties) { $all[$p.Name] = $p.Value }
                    }
                } catch {}
            }
            $all[$TaskName] = $State
            Save-JsonState -Path $stateFile -Data @{ Tasks = $all } -Depth 6
        }
    } catch {
        Log-Message "Aviso ao gravar o estado de notificacoes: $_"
    }
}

function Send-BackupNotification {
    param (
        [string]$Status,       # "SUCESSO" ou "FALHA"
        [string]$SubjectInfo,
        [string]$BodyDetails,
        [string]$ZipFile = "",
        [string]$ZipSize = "",
        [string]$FbkSize = "",
        [string]$DbPath = "",
        [string]$DbSize = "",
        [string]$DurationStr = "",
        [string]$GbakDurationStr = "",
        [string]$ZipDurationStr = "",
        [string]$CompressionRatio = "",
        [string]$FreeSpaceInfo = "",
        [string[]]$SuccessDests = @(),
        [string[]]$WarningDests = @(),
        [bool]$HardwareSmartFail = $false,
        [bool]$PreventiveAudit = $false,
        [string]$UnverifiedCopy = "",
        [int]$AlertSeverity = 1,
        [long]$AlertMetric = -1,
        [string]$VisualHtml = "",
        [string]$SpaceDrivesLabel = "",
        [string]$SpaceBrief = "",
        [bool]$SpaceAffectsBackup = $false
    )
    try {
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) {
            if (Test-Path $configFile) {
                try { $global:configData = Read-ConfigData -Path $configFile } catch {}
            }
        }
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) { return }

        $pref = $global:configData.Preferences
        $smtpServer = $pref.SmtpServer
        $recipient = $pref.RecipientEmail
        $sender = $pref.SenderEmail

        if ([string]::IsNullOrWhiteSpace($smtpServer) -or [string]::IsNullOrWhiteSpace($recipient) -or [string]::IsNullOrWhiteSpace($sender)) {
            return
        }

        # Carrega metadados do cliente e politica de urgencia
        $clientName = if (-not [string]::IsNullOrWhiteSpace($pref.ClientName)) { $pref.ClientName } else { "CLIENTE SISMOTEL" }
        $anyDeskId = if (-not [string]::IsNullOrWhiteSpace($pref.AnyDeskId)) { $pref.AnyDeskId } else { "N&atilde;o configurado" }
        $teamViewerId = if (-not [string]::IsNullOrWhiteSpace($pref.TeamViewerId)) { $pref.TeamViewerId } else { "N&atilde;o configurado" }
        $cooldownHours = if ($pref.FailureCooldownHours -gt 0) { [int]$pref.FailureCooldownHours } else { 12 }
        $hostName = $env:COMPUTERNAME

        # Estado anti-flood POR TAREFA. Antes era um estado unico para todas: o sucesso
        # de uma tarefa zerava o cooldown da outra (alerta a cada 2h alternando horas
        # pares/impares) e uma segunda falha diferente ficava escondida por 12h.
        # Para AVISO_ESPACO (saude do espaco dos discos do servidor), usa chave unica do
        # servidor para garantir no maximo 2 e-mails no total (nunca 2 por tarefa).
        $stateTaskKey = if ($Status -eq "AVISO_ESPACO") { "_SERVIDOR_ESPACO" } else { $TaskName }
        $state = Get-TaskNotificationState -TaskName $stateTaskKey

        $isRecovery = $false
        $shouldSend = $false
        $subjectTag = ""
        $bannerBg = "#10b981"
        $statusTitle = ""
        $bannerType = "OK"
        # v2.2.61: assunto em frase normal, escadas de aviso e "Resolvido"
        $assunto = ""
        $essencial = $false
        $hwOrdem = 0
        $semBackupTxt = ""
        $falhasAntes = 0
        $agora = Get-Date

        if ($Status -eq "SUCESSO") {
            $falhasAntes = [int]$state.ConsecutiveFailures
            $state.ConsecutiveFailures = 0
            $state.LastSuccess = $agora.ToString("o")

            if ($state.InFailureState -eq $true) {
                # RECUPERADO de falha: 1 e-mail "Resolvido" SO se um alerta de falha chegou
                # a ser entregue neste episodio. Sem alerta enviado, segue silencioso.
                $alertaSaiu = ([int]$state.FailureAlertsSent -gt 0) -or -not [string]::IsNullOrWhiteSpace("$($state.LastFailureAlert)")
                $state.InFailureState = $false
                $state.LastFailureAlert = $null
                $state.FailureAlertsSent = 0
                $state.FailureEpisodeStart = $null
                if ($WarningDests.Count -gt 0) { $state.InWarningState = $true }
                if (-not $alertaSaiu -or $pref.NotifyOnFailure -ne $true) {
                    Save-TaskNotificationState -TaskName $TaskName -State $state
                    Log-Message "Sistema recuperado de falha anterior. Backup voltou a funcionar normalmente (nenhum alerta havia sido enviado: notificacao suprimida - Zero Spam)."
                    return
                }
                Log-Message "Sistema recuperado de falha anterior: enviando 1 e-mail de RESOLVIDO (o cliente tinha recebido alerta de falha)."
                $Status = "RESOLVIDO"
                $isRecovery = $true
                $shouldSend = $true
                $essencial = $true
                $subjectTag = "[MEC RESOLVIDO]"
                $statusTitle = "RESOLVIDO: O BACKUP VOLTOU AO NORMAL"
                $assunto = "[MEC Shield] Resolvido: backup voltou ao normal - $TaskName"
            } elseif ($WarningDests.Count -eq 0 -and $state.InWarningState -eq $true) {
                # RECUPERADO de destino de rede offline - silencioso, apenas limpa o estado
                $state.InWarningState = $false
                $state.LastWarningAlert = $null
                Log-Message "Destino de rede reconectado. Sincronizacao voltou ao normal (notificacao suprimida - Zero Spam)."
                Save-TaskNotificationState -TaskName $TaskName -State $state
                return
            } else {
                if ($WarningDests.Count -gt 0) {
                    # Destino externo/rede inacessivel: registra estado mas NAO envia e-mail imediato.
                    # O alerta so sera enviado pelo Monitor de Rede apos 24h continuas sem sincronizacao,
                    # evitando notificacoes desnecessarias por quedas rapidas de rede ou computador desligado temporariamente.
                    $state.InWarningState = $true
                    Log-Message "AVISO SILENCIOSO DE REDE: Destino(s) externo(s) inacessivel(is) nesta rotina. Monitorando acumulo (alerta sera enviado somente apos 24h continuas sem sincronizacao)."
                    Log-Message "Destinos nao sincronizados: $($WarningDests -join ' | ')"
                    Save-TaskNotificationState -TaskName $TaskName -State $state
                    return
                } else {
                    # Silencio Total em Rotinas Normais com Sucesso (Zero Spam - nao envia e-mail em rotinas normais)
                    $state.InWarningState = $false
                    Log-Message "Notificacao por e-mail suprimida (Backup de rotina 100% gravado com sucesso - Zero Spam)."
                    Save-TaskNotificationState -TaskName $TaskName -State $state
                    return
                }
            }
        } elseif ($Status -eq "FALHA") {
            $state.InFailureState = $true
            $state.ConsecutiveFailures++
            if ([string]::IsNullOrWhiteSpace("$($state.FailureEpisodeStart)")) { $state.FailureEpisodeStart = $agora.ToString("o") }

            if ($pref.NotifyOnFailure -ne $true) {
                Save-TaskNotificationState -TaskName $TaskName -State $state
                return
            }

            # Escada anti-flood (v2.2.61): 1o alerta imediato, 2o apos o cooldown (12h),
            # depois 1 por dia enquanto continuar sem backup.
            $enviados = [int]$state.FailureAlertsSent
            if ($enviados -le 0 -and -not [string]::IsNullOrWhiteSpace("$($state.LastFailureAlert)")) { $enviados = 1 }  # estado gravado por versao anterior
            $state.FailureAlertsSent = $enviados
            $intervalo = Get-FailureAlertIntervalHours -Sent $enviados -CooldownHours $cooldownHours
            if ($intervalo -gt 0 -and (Test-WithinCooldown -Timestamp $state.LastFailureAlert -Hours $intervalo)) {
                $hoursSince = ((Get-Date) - [DateTime]::Parse("$($state.LastFailureAlert)")).TotalHours
                Log-Message "ANTI-FLOOD ATIVO: Alerta de falha ja enviado ha $([Math]::Round($hoursSince, 1))h ($enviados alerta(s) neste episodio). Proximo lembrete so apos ${intervalo}h. E-mail suprimido para nao lotar a caixa de entrada."
                Save-TaskNotificationState -TaskName $TaskName -State $state
                return
            }

            $shouldSend = $true
            # O 1o alerta de uma falha nova passa mesmo com o limite diario estourado.
            $essencial = ($enviados -le 0)
            $subjectTag = "[MEC ALERTA]"
            $bannerBg = "#dc2626"
            $bannerType = "ALERT"
            $baseSemBackup = if (-not [string]::IsNullOrWhiteSpace("$($state.LastSuccess)")) { "$($state.LastSuccess)" } else { "$($state.FailureEpisodeStart)" }
            try { $semBackupTxt = Format-ElapsedPt ($agora - [DateTime]::Parse($baseSemBackup)) } catch { $semBackupTxt = "" }
            if ($enviados -le 0 -or [string]::IsNullOrWhiteSpace($semBackupTxt)) {
                $statusTitle = "FALHA: O BACKUP NAO FOI SALVO"
                $assunto = "[MEC Shield] Alerta: backup nao foi salvo - $SubjectInfo"
            } else {
                $statusTitle = "FALHA CONTINUA: SEM BACKUP HA $($semBackupTxt.ToUpperInvariant())"
                $assunto = "[MEC Shield] Alerta: ainda sem backup ha $semBackupTxt - $SubjectInfo"
            }

            # NAO armar $state.LastFailureAlert aqui: o cooldown so e gravado depois que o
            # envio for confirmado, la no fim desta funcao.
            Save-TaskNotificationState -TaskName $TaskName -State $state
        } elseif ($Status -eq "AVISO") {
            # Problema de configuracao que NAO impediu o backup (ex.: banco encontrado
            # fora do caminho configurado). Avisa no maximo 1 vez a cada 24h por tarefa,
            # sem mexer no estado de falha.
            if ($pref.NotifyOnFailure -ne $true) { return }
            if (Test-WithinCooldown -Timestamp $state.LastConfigWarning -Hours 24) {
                Log-Message "Aviso de configuracao ja enviado nas ultimas 24h. E-mail suprimido (Zero Spam)."
                return
            }
            $shouldSend = $true
            $subjectTag = "[MEC AVISO]"
            $statusTitle = "ATENCAO: CONFIGURACAO PRECISA DE REVISAO"
            $assunto = "[MEC Shield] Aviso: $SubjectInfo"
            $bannerBg = "#d97706"
            $bannerType = "AVISO"
        } elseif ($Status -eq "AVISO_ENERGIA") {
            # v2.2.79: servidor desligando de forma inesperada varias vezes na semana.
            # Mesma escada do aviso de disco: no maximo 2 e-mails; volta so se piorar
            # (atencao -> critico, ou +3 desligamentos desde o ultimo aviso).
            $sevAtual = [Math]::Max(1, [Math]::Min(2, $AlertSeverity))
            $state.PwrOkSince = $null
            $decisao = Get-PreventiveDiskDecision -Sent ([int]$state.PwrSent) -LastWarning $state.PwrLast -Severity $sevAtual -Sectors $AlertMetric -LastSeverity ([int]$state.PwrSeverity) -LastSectors ([long]$state.PwrCount) -Now $agora -WorsenStep 3
            Save-TaskNotificationState -TaskName $TaskName -State $state
            if ($pref.NotifyOnFailure -ne $true) { return }
            if (-not $decisao.Send) {
                Log-Message "Aviso de desligamentos inesperados suprimido (Zero Spam): $([int]$state.PwrSent) de 2 e-mail(s) ja enviado(s). So volta a avisar se piorar."
                return
            }
            $hwOrdem = [int]$decisao.Order
            $shouldSend = $true
            $subjectTag = "[MEC AVISO ENERGIA]"
            $bannerBg = if ($sevAtual -ge 2) { "#dc2626" } else { "#d97706" }
            $bannerType = if ($sevAtual -ge 2) { "ALERT" } else { "ENERGIA" }
            if ($hwOrdem -eq 1 -and $decisao.Worsened) {
                $statusTitle = "PIOROU: O SERVIDOR CONTINUA DESLIGANDO SOZINHO ($AlertMetric VEZES EM 7 DIAS)"
                $assunto = "[MEC Shield] Piorou: servidor desligou sozinho $AlertMetric vezes em 7 dias"
            } elseif ($hwOrdem -eq 1) {
                $statusTitle = "AVISO: O SERVIDOR DESLIGOU SOZINHO $AlertMetric VEZES EM 7 DIAS"
                $assunto = "[MEC Shield] Aviso: servidor desligou sozinho $AlertMetric vezes em 7 dias"
            } else {
                $statusTitle = "ULTIMO LEMBRETE: O SERVIDOR CONTINUA DESLIGANDO SOZINHO"
                $assunto = "[MEC Shield] Ultimo lembrete: servidor continua desligando sozinho - nao vamos repetir"
            }
        } elseif ($Status -eq "AVISO_ESPACO") {
            # v2.2.80: aviso preventivo de espaco livre baixo em disco local (ex.: C: apertado
            # sem nenhuma rotina de backup apontada para ele). Mesma escada Zero Spam:
            # no maximo 2 e-mails (agora e +7 dias) e depois silencio; so volta se piorar
            # (atencao -> critico, ou queda adicional >= 2 GB livres).
            $sevAtual = [Math]::Max(1, [Math]::Min(2, $AlertSeverity))
            $state.LowSpaceOkSince = $null
            $decisao = Get-PreventiveDiskDecision -Sent ([int]$state.LowSpaceSent) -LastWarning $state.LowSpaceLast -Severity $sevAtual -Sectors $AlertMetric -LastSeverity ([int]$state.LowSpaceSeverity) -LastSectors ([long]$state.LowSpaceMetric) -Now $agora -WorsenStep 2048
            Save-TaskNotificationState -TaskName $stateTaskKey -State $state
            if ($pref.NotifyOnFailure -ne $true) { return }
            if (-not $decisao.Send) {
                Log-Message "Aviso preventivo de espaco em disco suprimido (Zero Spam): $([int]$state.LowSpaceSent) de 2 e-mail(s) ja enviado(s). So volta a avisar se o espaco piorar."
                return
            }
            if ($decisao.Worsened) { Log-Message "PIOROU: o espaco livre em disco diminuiu ainda mais desde o ultimo aviso. Novo aviso preventivo liberado." }
            $hwOrdem = [int]$decisao.Order
            $shouldSend = $true
            $subjectTag = "[MEC AVISO ESPACO]"
            $bannerBg = if ($sevAtual -ge 2) { "#dc2626" } else { "#d97706" }
            $bannerType = if ($sevAtual -ge 2) { "ALERT" } else { "DISCOS" }
            $driveLbl = if (-not [string]::IsNullOrWhiteSpace($SpaceDrivesLabel)) { $SpaceDrivesLabel.Trim() } else { "C:" }
            $gravTxt = if ($sevAtual -ge 2) { "COM ESPACO CRITICO" } else { "COM POUCO ESPACO LIVRE" }
            $gravAssunto = if ($sevAtual -ge 2) { "esta com espaco critico" } else { "esta com pouco espaco livre" }
            if ($hwOrdem -eq 1 -and $decisao.Worsened) {
                $statusTitle = "PIOROU: DISCO $driveLbl $gravTxt"
                $assunto = "[MEC Shield] Piorou: espaco livre no disco $driveLbl diminuiu (backups seguem normais)"
            } elseif ($hwOrdem -eq 1) {
                $statusTitle = "AVISO DE ESPACO: DISCO $driveLbl $gravTxt"
                $assunto = "[MEC Shield] Aviso de espaco: disco $driveLbl $gravAssunto (backups normais)"
            } else {
                $statusTitle = "ULTIMO LEMBRETE: DISCO $driveLbl CONTINUA $gravTxt"
                $assunto = "[MEC Shield] Ultimo lembrete: disco $driveLbl continua com pouco espaco - nao vamos repetir"
            }
        } elseif ($Status -eq "AVISO_HARDWARE" -and $PreventiveAudit) {
            # v2.2.79: aviso preventivo de disco (auditoria + CrystalDiskInfo). Escada propria:
            # no maximo 2 e-mails por problema; so volta a avisar se piorar.
            $sevAtual = [Math]::Max(1, [Math]::Min(2, $AlertSeverity))
            $state.PrevDiskOkSince = $null
            $decisao = Get-PreventiveDiskDecision -Sent ([int]$state.PrevDiskSent) -LastWarning $state.PrevDiskLast -Severity $sevAtual -Sectors $AlertMetric -LastSeverity ([int]$state.PrevDiskSeverity) -LastSectors ([long]$state.PrevDiskSectors) -Now $agora
            Save-TaskNotificationState -TaskName $TaskName -State $state
            if ($pref.NotifyOnFailure -ne $true) { return }
            if (-not $decisao.Send) {
                Log-Message "Aviso preventivo de disco suprimido (Zero Spam): $([int]$state.PrevDiskSent) de 2 e-mail(s) ja enviado(s) para este problema. So volta a avisar se o disco piorar."
                return
            }
            if ($decisao.Worsened) { Log-Message "PIOROU: o disco ficou mais grave desde o ultimo aviso (CrystalDiskInfo). Novo aviso preventivo liberado." }
            $hwOrdem = [int]$decisao.Order
            $shouldSend = $true
            $subjectTag = "[MEC AVISO DISCO]"
            $bannerBg = if ($sevAtual -ge 2) { "#dc2626" } else { "#d97706" }
            $bannerType = if ($sevAtual -ge 2) { "ALERT" } else { "DISCOS" }
            $gravTxt = if ($sevAtual -ge 2) { "EM ESTADO CRITICO" } else { "PRECISA DE ATENCAO" }
            $gravAssunto = if ($sevAtual -ge 2) { "em estado critico" } else { "precisa de atencao" }
            if ($hwOrdem -eq 1 -and $decisao.Worsened) {
                $statusTitle = "PIOROU: UM DISCO DO SERVIDOR $gravTxt"
                $assunto = "[MEC Shield] Piorou: um disco do servidor $gravAssunto"
            } elseif ($hwOrdem -eq 1) {
                $statusTitle = "AVISO PREVENTIVO: UM DISCO DO SERVIDOR $gravTxt"
                $assunto = "[MEC Shield] Aviso preventivo: um disco do servidor $gravAssunto"
            } else {
                $statusTitle = "ULTIMO LEMBRETE: O DISCO DO SERVIDOR CONTINUA $gravTxt"
                $assunto = "[MEC Shield] Ultimo lembrete: disco do servidor continua $gravAssunto - nao vamos repetir"
            }
        } elseif ($Status -eq "AVISO_HARDWARE") {
            # Backup SALVO (2a rodada), mas o servidor deu leitura instavel de disco ou
            # memoria. Escada (v2.2.61): 1o agora, 2o apos 3 dias, 3o apos mais 7 dias,
            # depois silencio (lembrete a cada 30 dias). Recomeca se PIORAR (SMART passou a
            # acusar falha) ou se o problema voltar depois de 14 dias sem acontecer.
            $enviadosHw = [int]$state.HwWarningsSent
            if ($enviadosHw -le 0 -and (Test-WithinCooldown -Timestamp $state.LastHardwareWarning -Hours 336)) {
                # estado gravado pela 2.2.60 (so tinha LastHardwareWarning)
                $enviadosHw = 1
                if ([string]::IsNullOrWhiteSpace("$($state.HwLastWarning)")) { $state.HwLastWarning = $state.LastHardwareWarning }
            }
            $ultimoEvento = $null
            try { if (-not [string]::IsNullOrWhiteSpace("$($state.HwLastEvent)")) { $ultimoEvento = [DateTime]::Parse("$($state.HwLastEvent)") } } catch {}
            if ($null -ne $ultimoEvento -and ($agora - $ultimoEvento).TotalDays -ge 14) {
                if ($enviadosHw -gt 0) { Log-Message "Instabilidade de hardware voltou apos 14+ dias sem ocorrencia: escada de avisos reiniciada." }
                $enviadosHw = 0
                $state.HwSmartFail = $false
            }
            if ($HardwareSmartFail -and -not [bool]$state.HwSmartFail) {
                if ($enviadosHw -gt 0) { Log-Message "PIOROU: o SMART passou a acusar falha num disco do servidor. Escada de avisos de hardware reiniciada." }
                $enviadosHw = 0
            }
            $state.HwSmartFail = ([bool]$state.HwSmartFail -or $HardwareSmartFail)
            $state.HwLastEvent = $agora.ToString("o")
            $state.HwWarningsSent = $enviadosHw
            Save-TaskNotificationState -TaskName $TaskName -State $state

            if ($pref.NotifyOnFailure -ne $true) { return }
            if (-not (Get-HardwareWarningDue -Sent $enviadosHw -LastWarning $state.HwLastWarning -Now $agora)) {
                Log-Message "Aviso de hardware suprimido (Zero Spam): $([Math]::Min($enviadosHw, 3)) de 3 aviso(s) ja enviado(s). Proximo so no prazo da escada ou se piorar."
                return
            }
            $hwOrdem = $enviadosHw + 1
            $shouldSend = $true
            $subjectTag = "[MEC AVISO HARDWARE]"
            $bannerBg = "#d97706"
            $bannerType = "DISCOS"
            $hwAlvo = "DISCO/MEMORIA DO SERVIDOR CONTINUA INSTAVEL"
            $hwAlvoAssunto = "disco/memoria do servidor continua instavel"
            if ($hwOrdem -eq 1) {
                $statusTitle = "BACKUP SALVO, MAS O SERVIDOR TEM DISCO/MEMORIA INSTAVEL"
                $assunto = "[MEC Shield] Aviso: backup salvo, mas o disco/memoria do servidor esta instavel"
            } elseif ($hwOrdem -eq 2) {
                $statusTitle = "LEMBRETE (2 DE 3): $hwAlvo"
                $assunto = "[MEC Shield] Lembrete (2 de 3): $hwAlvoAssunto"
            } elseif ($hwOrdem -eq 3) {
                $statusTitle = "ULTIMO AVISO (3 DE 3): $hwAlvo"
                $assunto = "[MEC Shield] Ultimo aviso (3 de 3): $hwAlvoAssunto - nao vamos repetir este alerta"
            } else {
                $statusTitle = "LEMBRETE MENSAL: $hwAlvo"
                $assunto = "[MEC Shield] Lembrete mensal: $hwAlvoAssunto"
            }
        }

        if (-not $shouldSend) { return }

        # Tudo que vem de mensagens de erro, caminhos e config entra no HTML escapado.
        $clientNameHtml = ConvertTo-HtmlSafe $clientName
        $diag = if ($Status -eq "FALHA" -or $Status -eq "AVISO" -or $Status -eq "AVISO_HARDWARE" -or $Status -eq "AVISO_ENERGIA") { Get-FailureDiagnosis -Text $BodyDetails -SubjectInfo $SubjectInfo } else { $null }
        $bodyDetailsRaw = "$BodyDetails"

        # ---- TOPO (v2.2.61): 3 respostas antes de qualquer detalhe tecnico ----
        $pfxTopo = Get-Variable -Name basePrefix -ValueOnly -ErrorAction SilentlyContinue
        if ([string]::IsNullOrWhiteSpace("$pfxTopo")) { $pfxTopo = $TaskName }
        $destTopo = @(Get-Variable -Name resolvedDestList -ValueOnly -ErrorAction SilentlyContinue | Where-Object { $_ })
        if ($destTopo.Count -eq 0) {
            try {
                $tkTopo = @($global:configData.Tasks | Where-Object { $_.TaskName -eq $TaskName }) | Select-Object -First 1
                if ($null -ne $tkTopo -and $null -ne $tkTopo.Destinations) { $destTopo = @($tkTopo.Destinations) }
            } catch {}
        }
        $ultimoBom = ""
        try { $ultimoBom = Get-LastGoodBackupText -Prefix "$pfxTopo" -Destinations $destTopo } catch {}
        $ultimoBomHtml = ConvertTo-HtmlSafe $ultimoBom
        $topoCor = "#d97706"
        $topoSeguroCor = "#fde68a"
        $topoAconteceu = ""
        $topoSeguro = ""
        $topoFazer = ""
        $topoNota = ""
        $primeiroPasso = if ($null -ne $diag -and @($diag.Passos).Count -gt 0) { @($diag.Passos)[0] } else { "" }
        if ($Status -eq "FALHA") {
            $topoCor = "#dc2626"
            $topoSeguroCor = "#fecaca"
            $topoAconteceu = if ($null -ne $diag) { $diag.Titulo } else { ConvertTo-HtmlSafe $SubjectInfo }
            if ([int]$state.FailureAlertsSent -gt 0 -and $semBackupTxt) { $topoAconteceu += " (sem backup h&aacute; $semBackupTxt)" }
            $topoSeguro = "<strong>N&Atilde;O.</strong> O backup desta rotina n&atilde;o foi salvo."
            if ($ultimoBomHtml) { $topoSeguro += " O &uacute;ltimo backup v&aacute;lido continua guardado: $ultimoBomHtml." }
            if (-not [string]::IsNullOrWhiteSpace($UnverifiedCopy)) { $topoSeguro += " Uma c&oacute;pia N&Atilde;O conferida (&uacute;ltimo recurso) ficou em $(ConvertTo-HtmlSafe $UnverifiedCopy): use s&oacute; se nenhum backup v&aacute;lido restaurar." }
            $topoFazer = if ($primeiroPasso) { $primeiroPasso } else { "Acessar o servidor e seguir os passos de A&Ccedil;&Atilde;O RECOMENDADA abaixo." }
            if ([int]$state.FailureAlertsSent -gt 0) { $topoNota = "Lembrete de uma falha que continua. Enquanto n&atilde;o for resolvida, o MEC Shield avisa no m&aacute;ximo 1 vez por dia." }
        } elseif ($Status -eq "AVISO_HARDWARE") {
            if ($PreventiveAudit) {
                # Alerta da auditoria diaria: nenhum backup falhou, so ha risco no disco (CrystalDiskInfo).
                if ($AlertSeverity -ge 2) {
                    $topoCor = "#dc2626"
                    $topoAconteceu = "A verifica&ccedil;&atilde;o autom&aacute;tica de hoje encontrou um disco do servidor em estado <strong>CR&Iacute;TICO</strong>. Ele pode parar de funcionar a qualquer momento."
                    $topoFazer = "<strong>Trocar o disco marcado em vermelho</strong> (veja SA&Uacute;DE DOS DISCOS abaixo) o quanto antes e manter uma c&oacute;pia do backup em outro computador ou na rede."
                } else {
                    $topoAconteceu = "A verifica&ccedil;&atilde;o autom&aacute;tica de hoje encontrou um disco do servidor com <strong>sinais de desgaste</strong>. Ele ainda funciona, mas tende a piorar com o tempo."
                    $topoFazer = "<strong>Programar a troca do disco marcado em amarelo</strong> (veja SA&Uacute;DE DOS DISCOS abaixo). N&atilde;o &eacute; urgente hoje, mas n&atilde;o deixe para depois."
                }
                $topoSeguro = "<strong>SIM.</strong> Nenhum backup falhou: as c&oacute;pias continuam sendo salvas e conferidas."
                if ($ultimoBomHtml) { $topoSeguro += " &Uacute;ltimo backup v&aacute;lido: $ultimoBomHtml." }
            } else {
                $topoAconteceu = "O disco ou a mem&oacute;ria do servidor deu leitura inst&aacute;vel. O MEC Shield percebeu, descartou a c&oacute;pia duvidosa e refez o backup em outra pasta."
                $topoSeguro = "<strong>SIM.</strong> O backup foi salvo e conferido (SHA-256 id&ecirc;ntico ao banco)."
                if ($ultimoBomHtml) { $topoSeguro += " &Uacute;ltimo backup v&aacute;lido: $ultimoBomHtml." }
                $topoFazer = "Trocar o disco indicado em SA&Uacute;DE DO ARMAZENAMENTO (abaixo) ou testar a mem&oacute;ria (mdsched). N&atilde;o &eacute; urgente hoje: o MEC Shield est&aacute; contornando sozinho."
            }
            $topoNota = if ($PreventiveAudit) {
                if ($hwOrdem -le 1) { "Aviso 1 de no m&aacute;ximo 2. Se nada mudar, mandamos s&oacute; mais um lembrete daqui a 7 dias e depois paramos. Voltamos a avisar apenas se o disco piorar." }
                else { "&Uacute;ltimo lembrete sobre este disco. N&atilde;o vamos repetir este e-mail; voltamos a avisar apenas se o disco piorar." }
            } elseif ($hwOrdem -le 3) { "Aviso $hwOrdem de 3. Depois do 3&ordm; o MEC Shield para de repetir este alerta e s&oacute; volta a avisar se piorar." } else { "Lembrete mensal: o problema continua. O MEC Shield segue contornando sozinho." }
        } elseif ($Status -eq "AVISO_ENERGIA") {
            $topoCor = if ($AlertSeverity -ge 2) { "#dc2626" } else { "#d97706" }
            $topoAconteceu = "Nos &uacute;ltimos 7 dias o servidor <strong>desligou sozinho $AlertMetric vezes</strong>, sem ningu&eacute;m mandar desligar. Isso costuma ser <strong>falta de energia</strong>, <strong>fonte do computador ruim</strong> ou <strong>nobreak com bateria fraca</strong>."
            $topoSeguro = "<strong>SIM, por enquanto.</strong> Os backups continuam sendo salvos e conferidos. Mas cada desligamento brusco pode estragar o banco do Sismotel."
            if ($ultimoBomHtml) { $topoSeguro += " &Uacute;ltimo backup v&aacute;lido: $ultimoBomHtml." }
            $topoFazer = "<strong>Ligar o servidor num nobreak</strong> (ou testar a bateria do que j&aacute; existe). Se n&atilde;o falta energia no local, <strong>trocar a fonte do servidor</strong>."
            $topoNota = if ($hwOrdem -le 1) { "Aviso 1 de no m&aacute;ximo 2. Se continuar, mandamos s&oacute; mais um lembrete daqui a 7 dias e depois paramos. Voltamos a avisar apenas se piorar." } else { "&Uacute;ltimo lembrete sobre este problema. N&atilde;o vamos repetir este e-mail; voltamos a avisar apenas se piorar." }
        } elseif ($Status -eq "AVISO_ESPACO") {
            $topoCor = if ($AlertSeverity -ge 2) { "#dc2626" } else { "#d97706" }
            $driveLblRaw = if (-not [string]::IsNullOrWhiteSpace($SpaceDrivesLabel)) { $SpaceDrivesLabel.Trim() } else { "C:" }
            $driveLblHtml = ConvertTo-HtmlSafe $driveLblRaw
            $spaceBriefHtml = if (-not [string]::IsNullOrWhiteSpace($SpaceBrief)) { " (" + (ConvertTo-HtmlSafe $SpaceBrief.Trim()) + ")" } else { "" }
            if ($SpaceAffectsBackup) {
                $topoAconteceu = "O disco <strong>$driveLblHtml</strong> do servidor est&aacute; com pouco espa&ccedil;o livre$spaceBriefHtml. Este disco guarda o banco ou backups: liberar espa&ccedil;o agora evita falhas futuras."
            } else {
                $topoAconteceu = "O disco <strong>$driveLblHtml</strong> do servidor est&aacute; com pouco espa&ccedil;o livre$spaceBriefHtml. <strong>Nenhuma rotina de backup grava neste disco</strong>, mas o Windows pode ficar lento ou travar se o espa&ccedil;o acabar."
            }
            $topoSeguro = "<strong>SIM.</strong> Nenhum backup falhou: as c&oacute;pias continuam sendo salvas e conferidas normalmente."
            if ($ultimoBomHtml) { $topoSeguro += " &Uacute;ltimo backup v&aacute;lido: $ultimoBomHtml." }
            $topoFazer = "Quando puder, conectar no servidor e limpar arquivos desnecess&aacute;rios no disco indicado em <strong>ESPA&Ccedil;O NOS DISCOS</strong> abaixo (Downloads, lixeira, instaladores antigos)."
            $topoNota = if ($hwOrdem -le 1) { "Aviso 1 de no m&aacute;ximo 2. Se nada mudar, mandamos s&oacute; mais um lembrete daqui a 7 dias e depois paramos. Voltamos a avisar apenas se o espa&ccedil;o diminuir ainda mais." } else { "&Uacute;ltimo lembrete sobre o espa&ccedil;o deste disco. N&atilde;o vamos repetir este e-mail; voltamos a avisar apenas se o espa&ccedil;o diminuir ainda mais." }
        } elseif ($Status -eq "AVISO") {
            $topoAconteceu = if ($null -ne $diag) { $diag.Titulo } else { ConvertTo-HtmlSafe $SubjectInfo }
            $topoSeguro = "<strong>SIM.</strong> Este aviso n&atilde;o impede o backup: a rotina continua normalmente."
            $topoFazer = if ($primeiroPasso) { $primeiroPasso } else { "Revisar a configura&ccedil;&atilde;o da tarefa no painel do MEC Shield." }
        } elseif ($Status -eq "RESOLVIDO") {
            $topoCor = "#10b981"
            $topoSeguroCor = "#a7f3d0"
            $topoAconteceu = "O backup da tarefa $(ConvertTo-HtmlSafe $TaskName) voltou a funcionar depois de $falhasAntes rotina(s) com falha."
            $topoSeguro = "<strong>SIM.</strong>"
            if ($ultimoBomHtml) { $topoSeguro += " &Uacute;ltimo backup v&aacute;lido: $ultimoBomHtml." }
            $topoFazer = "Nada. Os alertas anteriores est&atilde;o encerrados."
        }
        $suprimidosHoje = 0
        try { $suprimidosHoje = [int](Get-MailBudgetState).Suprimidos } catch {}

        # Auto-preenchimento inteligente de telemetria se nao passado pelo chamador (antes do escape HTML)
        $rawDbPath = "$DbPath"
        if ([string]::IsNullOrWhiteSpace($DurationStr) -and $null -ne $global:routineTimer -and $global:routineTimer.ElapsedMilliseconds -gt 0) {
            $DurationStr = Format-DurationText $global:routineTimer.Elapsed
        }
        if ([string]::IsNullOrWhiteSpace($FreeSpaceInfo)) {
            try {
                $targetPath = if (-not [string]::IsNullOrWhiteSpace($rawDbPath)) { $rawDbPath } else { "C:\" }
                $driveLetter = [System.IO.Path]::GetPathRoot($targetPath)
                if (-not [string]::IsNullOrWhiteSpace($driveLetter)) {
                    $dInfo = New-Object System.IO.DriveInfo($driveLetter)
                    if ($dInfo.IsReady) {
                        $freeGB = [Math]::Round($dInfo.AvailableFreeSpace / 1GB, 1)
                        $totalGB = [Math]::Round($dInfo.TotalSize / 1GB, 1)
                        $FreeSpaceInfo = "$driveLetter ($freeGB GB livres de $totalGB GB)"
                        $curTempDir = Get-Variable -Name tempDir -ValueOnly -ErrorAction SilentlyContinue
                        $tempDrive = if (-not [string]::IsNullOrWhiteSpace("$curTempDir")) { [System.IO.Path]::GetPathRoot("$curTempDir") } else { "" }
                        if (-not [string]::IsNullOrWhiteSpace($tempDrive) -and $tempDrive -ine $driveLetter) {
                            try {
                                $tInfo = New-Object System.IO.DriveInfo($tempDrive)
                                if ($tInfo.IsReady) {
                                    $tFreeGB = [Math]::Round($tInfo.AvailableFreeSpace / 1GB, 1)
                                    $tTotalGB = [Math]::Round($tInfo.TotalSize / 1GB, 1)
                                    $FreeSpaceInfo += " | Temp ${tempDrive} ($tFreeGB GB livres de $tTotalGB GB)"
                                } else {
                                    $FreeSpaceInfo += " | Temp ${tempDrive} (indisponivel)"
                                }
                            } catch {
                                $FreeSpaceInfo += " | Temp ${tempDrive} (inacessivel)"
                            }
                        }
                    }
                }
            } catch {}
        }
        $dSize = $DbSize -as [double]
        $zSize = $ZipSize -as [double]
        if ([string]::IsNullOrWhiteSpace($CompressionRatio) -and $null -ne $dSize -and $null -ne $zSize -and $dSize -gt 0 -and $zSize -gt 0) {
            $pct = [Math]::Round((1.0 - ($zSize / $dSize)) * 100, 1)
            if ($pct -gt 0) {
                $CompressionRatio = "$pct% menor"
            }
        }

        $BodyDetails = ConvertTo-HtmlSafe $BodyDetails
        $DbPath = ConvertTo-HtmlSafe $DbPath
        $TaskNameHtml = ConvertTo-HtmlSafe $TaskName
        $FreeSpaceInfoHtml = ConvertTo-HtmlSafe $FreeSpaceInfo
        $ZipFileLeafHtml = if (-not [string]::IsNullOrWhiteSpace($ZipFile)) { ConvertTo-HtmlSafe (Split-Path $ZipFile -Leaf) } else { "" }
        $SuccessDests = @($SuccessDests | ForEach-Object { ConvertTo-HtmlSafe $_ })
        $WarningDests = @($WarningDests | ForEach-Object { ConvertTo-HtmlSafe $_ })

        $remoteBadges = Get-RemoteBadgesHtml -anyDeskId $anyDeskId -teamViewerId $teamViewerId
        $port = if ($pref.SmtpPort -gt 0) { [int]$pref.SmtpPort } else { 587 }
        $useSsl = if ($null -ne $pref.SmtpUseSsl) { [bool]$pref.SmtpUseSsl } else { $false }
        $timestampNow = Get-Date -Format 'dd/MM/yyyy HH:mm:ss'

        $isOddTask = ($TaskName -match "EXTERN" -or $TaskName -eq "BKP_EXTERNO")
        $taskBadgeHtml = if ($isOddTask) {
            "<span style='display:inline-block; margin-left:8px; padding:3px 8px; border-radius:4px; font-size:11.5px; font-weight:700; background-color:#1e3a8a; color:#93c5fd; border:1px solid #3b82f6;'>C&Oacute;PIA EXTERNA (HORAS &Iacute;MPARES)</span>"
        } else {
            "<span style='display:inline-block; margin-left:8px; padding:3px 8px; border-radius:4px; font-size:11.5px; font-weight:700; background-color:#064e3b; color:#6ee7b7; border:1px solid #10b981;'>BACKUP LOCAL NO SERVIDOR (HORAS PARES)</span>"
        }

        $isNetFailure = ($isOddTask -or $SubjectInfo -match "Externo|Rede|Terminal" -or $BodyDetails -match "CONECTIVIDADE|REDE EXTERNA")
        $recActionsHtml = if ($null -ne $diag) {
            $passosHtml = "<div style='margin-bottom:8px;'><strong>1.</strong> Conectar no servidor (AnyDesk <strong>$anyDeskId</strong> ou TeamViewer <strong>$teamViewerId</strong>).</div>"
            $n = 2
            foreach ($passo in $diag.Passos) {
                $passosHtml += "<div style='margin-bottom:8px;'><strong>$n.</strong> $passo</div>"
                $n++
            }
            $passosHtml += "<div style='font-size:12px; color:#94a3b8;'>Log completo da rotina: <code>C:\Microtecs\FIBS\logs\</code></div>"
            $passosHtml
        } elseif ($isNetFailure) {
            @"
            <div style='margin-bottom:8px;'>
              <strong>1. Terminal da Recep&ccedil;&atilde;o:</strong> Verificar se o computador de destino est&aacute; ligado, n&atilde;o est&aacute; hibernando e com cabo de rede conectado.
            </div>
            <div style='margin-bottom:8px;'>
              <strong>2. Compartilhamento do Windows:</strong> Confirmar se a pasta de backup continua compartilhada na rede e acess&iacute;vel.
            </div>
            <div style='margin-bottom:8px;'>
              <strong>3. Permiss&atilde;o de Grava&ccedil;&atilde;o:</strong> A pasta precisa aceitar grava&ccedil;&atilde;o da conta do servidor (servi&ccedil;o SYSTEM). Na pasta do terminal, as abas Compartilhamento e Seguran&ccedil;a precisam liberar grava&ccedil;&atilde;o (ex.: Todos). Use o bot&atilde;o &quot;Testar Acesso como SYSTEM&quot; na tarefa.
            </div>
            <div>
              <strong>4. Banco de Dados Local:</strong> Nenhuma a&ccedil;&atilde;o necess&aacute;ria no banco Firebird (o banco est&aacute; 100% &iacute;ntegro e seguro no servidor).
            </div>
"@
        } else {
            @"
            <div style='margin-bottom:8px;'>
              <strong>1. Acesso Remoto:</strong> Conectar no servidor (AnyDesk <strong>$anyDeskId</strong> ou TeamViewer <strong>$teamViewerId</strong>).
            </div>
            <div style='margin-bottom:8px;'>
              <strong>2. Servi&ccedil;o Firebird:</strong> Abrir o <code>services.msc</code> e confirmar se o servi&ccedil;o <code>Firebird Server</code> est&aacute; em execu&ccedil;&atilde;o.
            </div>
            <div style='margin-bottom:8px;'>
              <strong>3. Espa&ccedil;o em Disco:</strong> Verificar se a unidade de destino possui espa&ccedil;o livre suficiente para armazenar o banco.
            </div>
            <div>
              <strong>4. Logs Detalhados:</strong> Consultar o log da rotina em <code>C:\Microtecs\FIBS\logs\</code>.
            </div>
"@
        }

        $durParts = @()
        if (-not [string]::IsNullOrWhiteSpace($GbakDurationStr) -and $GbakDurationStr -ne "N/A") { $durParts += "$(ConvertTo-HtmlSafe $GbakDurationStr) (GBAK)" }
        if (-not [string]::IsNullOrWhiteSpace($ZipDurationStr) -and $ZipDurationStr -ne "N/A") { $durParts += "$(ConvertTo-HtmlSafe $ZipDurationStr) (.GZ)" }
        $gbakZipRowHtml = if ($durParts.Count -gt 0) {
            "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;'>Extra&ccedil;&atilde;o &bull; Compress&atilde;o:</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#cbd5e1; font-size:14px;'>$($durParts -join ' &bull; ')</td>
                      </tr>"
        } else { "" }

        # v2.2.79: falha/aviso comum tambem didatico: POR QUE ACONTECEU (frase simples),
        # COMO RESOLVER (passos) e o detalhe tecnico pequeno no fim (antes: bloco vermelho
        # "MOTIVO IDENTIFICADO" com o texto tecnico no meio do e-mail).
        $erroHtml = ""
        if ($Status -eq "FALHA" -or $Status -eq "AVISO" -or $Status -eq "AVISO_HARDWARE") {
            $corCausa = if ($Status -eq "FALHA") { "#ef4444" } else { "#f59e0b" }
            $causaTitulo = if ($null -ne $diag) { $diag.Titulo } else { "Erro n&atilde;o reconhecido automaticamente" }
            $causaTexto = if ($null -ne $diag) { $diag.Causa } else { "O MEC Shield n&atilde;o reconheceu este erro. Siga os passos abaixo e, se n&atilde;o resolver, envie ao suporte os detalhes t&eacute;cnicos do fim deste e-mail." }
            if ($Status -eq "AVISO" -and $null -eq $diag) {
                # Aviso de configuracao sem regra conhecida: texto e passos de configuracao (nao de Firebird).
                $causaTitulo = "A configura&ccedil;&atilde;o da tarefa precisa de uma revis&atilde;o"
                $causaTexto = "O backup continua funcionando, mas algo na configura&ccedil;&atilde;o da tarefa <strong>$TaskNameHtml</strong> est&aacute; diferente do esperado: <em>$(ConvertTo-HtmlSafe $SubjectInfo)</em>."
                $recActionsHtml = "<div style='margin-bottom:8px;'><strong>1.</strong> Conectar no servidor (AnyDesk <strong>$anyDeskId</strong> ou TeamViewer <strong>$teamViewerId</strong>).</div><div style='margin-bottom:8px;'><strong>2.</strong> Abrir o painel do <strong>MEC Shield</strong> e clicar em <em>Editar Tarefa</em> ($TaskNameHtml).</div><div style='margin-bottom:8px;'><strong>3.</strong> Conferir o caminho do banco do Sismotel e as pastas de destino, salvar e usar <em>Testar Conex&atilde;o</em>.</div><div><strong>4.</strong> Rodar a tarefa manualmente pelo painel para confirmar.</div>"
            }
            $visualExtraErro = ""
            if (-not [string]::IsNullOrWhiteSpace($VisualHtml)) {
                $visualExtraErro = @"
          <tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' bgcolor='#1e293b' style='background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;'>
                <tr><td bgcolor='#0f172a' style='background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;'><span style='color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;'>[ ESPA&Ccedil;O NOS DISCOS DO SERVIDOR ]</span></td></tr>
                <tr><td bgcolor='#1e293b' style='background-color:#1e293b; padding:16px 18px;'>$VisualHtml</td></tr>
              </table>
            </td>
          </tr>
"@
            }
            $erroHtml = @"
          <tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' bgcolor='#1e293b' style='background-color:#1e293b; border:1px solid #334155; border-left:6px solid $corCausa; border-radius:8px; overflow:hidden;'>
                <tr><td bgcolor='#0f172a' style='background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;'><span style='color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;'>[ 3. POR QUE ACONTECEU ]</span></td></tr>
                <tr><td bgcolor='#1e293b' style='background-color:#1e293b; padding:16px 18px;'>
                  <div style='font-size:16px; font-weight:800; color:#ffffff;'>$causaTitulo</div>
                  <div style='margin-top:6px; font-size:14.5px; color:#e2e8f0; line-height:1.6;'>$causaTexto</div>
                </td></tr>
              </table>
            </td>
          </tr>
          $visualExtraErro
          <tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' bgcolor='#1e293b' style='background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;'>
                <tr><td bgcolor='#0f172a' style='background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;'><span style='color:#fbbf24; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;'>[ 4. COMO RESOLVER ]</span></td></tr>
                <tr><td bgcolor='#1e293b' style='background-color:#1e293b; padding:16px 18px; font-size:14px; color:#e2e8f0; line-height:1.7;'>$recActionsHtml</td></tr>
              </table>
            </td>
          </tr>
          $(if ($BodyDetails) { "<tr><td bgcolor='#111827' style='background-color:#111827; padding:8px 28px 14px 28px;'><div style='font-size:11px; color:#64748b; text-transform:uppercase; letter-spacing:0.5px;'>Detalhe t&eacute;cnico (para o suporte)</div><div style='margin-top:4px; font-family:Consolas,monospace; white-space:pre-wrap; word-break:break-all; font-size:11px; color:#64748b; line-height:1.5;'>$BodyDetails</div></td></tr>" })
"@
        }

        # v2.2.79+: avisos preventivos (saude de disco, energia, espaco em disco) = e-mail didatico.
        $preventivoHtml = ""
        if (($Status -eq "AVISO_HARDWARE" -and $PreventiveAudit) -or $Status -eq "AVISO_ENERGIA" -or $Status -eq "AVISO_ESPACO") {
            $ehEnergia = ($Status -eq "AVISO_ENERGIA")
            $ehEspaco = ($Status -eq "AVISO_ESPACO")
            $secTitulo = if ($ehEnergia) { "[ 3. DESLIGAMENTOS DOS &Uacute;LTIMOS 7 DIAS ]" } elseif ($ehEspaco) { "[ 3. ESPA&Ccedil;O NOS DISCOS DO SERVIDOR ]" } else { "[ 3. SA&Uacute;DE DOS DISCOS ]" }
            $secLegenda = if ($ehEnergia) { "Lido do registro de eventos do Windows. Hist&oacute;rico completo no servidor: <code>C:\Microtecs\FIBS\logs\desligamentos.log</code>" } elseif ($ehEspaco) { "Leitura autom&aacute;tica dos discos fixos do servidor. <span style='color:#4ade80;'>&#9632;</span> Saud&aacute;vel &nbsp; <span style='color:#fbbf24;'>&#9632;</span> Aten&ccedil;&atilde;o &nbsp; <span style='color:#f87171;'>&#9632;</span> Cr&iacute;tico." } else { "Leitura autom&aacute;tica do CrystalDiskInfo (o mesmo resultado que aparece na tela do programa). <span style='color:#4ade80;'>&#9632;</span> Saud&aacute;vel &nbsp; <span style='color:#fbbf24;'>&#9632;</span> Aten&ccedil;&atilde;o &nbsp; <span style='color:#f87171;'>&#9632;</span> Cr&iacute;tico. Hist&oacute;rico: <code>C:\Microtecs\FIBS\logs\saude_discos.log</code>" }
            $cardsBloco = if (-not [string]::IsNullOrWhiteSpace($VisualHtml)) { $VisualHtml } elseif ($ehEspaco) { "<div style='color:#cbd5e1; font-size:14px;'>Veja o espa&ccedil;o livre de cada unidade nos detalhes abaixo.</div>" } else { "<div style='color:#cbd5e1; font-size:14px;'>O CrystalDiskInfo n&atilde;o conseguiu ler os discos deste servidor. Veja os detalhes para o suporte abaixo.</div>" }
            $passosPrev = "<div style='margin-bottom:8px;'><strong>1.</strong> Conectar no servidor (AnyDesk <strong>$anyDeskId</strong> ou TeamViewer <strong>$teamViewerId</strong>).</div>"
            $np = 2
            if ($ehEspaco) {
                $passosEspaco = @(
                    "Abrir o Explorer (<strong>Este Computador</strong>) e conferir o disco marcado em amarelo ou vermelho acima.",
                    "Apagar arquivos grandes que n&atilde;o sejam backup (pasta Downloads, Lixeira, instaladores antigos ou arquivos tempor&aacute;rios do Windows).",
                    "Nenhuma a&ccedil;&atilde;o &eacute; necess&aacute;ria nas rotinas do MEC Shield: os backups continuam rodando normalmente nos discos com folga."
                )
                foreach ($passo in $passosEspaco) { $passosPrev += "<div style='margin-bottom:8px;'><strong>$np.</strong> $passo</div>"; $np++ }
            } elseif ($null -ne $diag) {
                foreach ($passo in $diag.Passos) { $passosPrev += "<div style='margin-bottom:8px;'><strong>$np.</strong> $passo</div>"; $np++ }
            }
            $preventivoHtml = @"
          <tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' bgcolor='#1e293b' style='background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;'>
                <tr><td bgcolor='#0f172a' style='background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;'><span style='color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;'>$secTitulo</span></td></tr>
                <tr><td bgcolor='#1e293b' style='background-color:#1e293b; padding:16px 18px;'>
                  $cardsBloco
                  <div style='margin-top:6px; font-size:12px; color:#94a3b8;'>$secLegenda</div>
                </td></tr>
              </table>
            </td>
          </tr>
          <tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' bgcolor='#1e293b' style='background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;'>
                <tr><td bgcolor='#0f172a' style='background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;'><span style='color:#fbbf24; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;'>[ 4. O QUE FAZER ]</span></td></tr>
                <tr><td bgcolor='#1e293b' style='background-color:#1e293b; padding:16px 18px; font-size:14px; color:#e2e8f0; line-height:1.7;'>$passosPrev</td></tr>
              </table>
            </td>
          </tr>
          <tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px 14px 28px;'>
              <div style='font-size:11px; color:#64748b; text-transform:uppercase; letter-spacing:0.5px;'>Detalhe t&eacute;cnico (para o suporte, pode ignorar)</div>
              <div style='margin-top:4px; font-family:Consolas,monospace; white-space:pre-wrap; word-break:break-all; font-size:11px; color:#64748b; line-height:1.5;'>$BodyDetails</div>
            </td>
          </tr>
"@
        }

        $htmlBody = @"
<!DOCTYPE html>
<html lang="pt-BR">
<head>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <meta name="color-scheme" content="light dark">
  <meta name="supported-color-schemes" content="light dark">
  <title>MEC Shield Enterprise</title>
</head>
<body bgcolor="#090d16" style="margin:0; padding:0; background-color:#090d16; font-family:'Segoe UI', -apple-system, BlinkMacSystemFont, Roboto, Helvetica, Arial, sans-serif; -webkit-font-smoothing:antialiased; color:#f8fafc;">
  <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#090d16" style="background-color:#090d16; padding:25px 10px;">
    <tr>
      <td align="center" bgcolor="#090d16" style="background-color:#090d16;">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#111827" style="max-width:660px; background-color:#111827; border-radius:12px; overflow:hidden; border:1px solid #1e293b; box-shadow:0 20px 25px -5px rgba(0, 0, 0, 0.7);">
          
          <!-- BANNER OFICIAL MEC (INLINE CID - 100% LIMPO E NITIDO) -->
          <tr>
            <td align="center" bgcolor="#0f172a" style="background-color:#0f172a; padding:0; margin:0; line-height:0;">
              <img src="cid:mec_header" alt="MEC Shield Enterprise" width="660" style="display:block; width:100%; max-width:660px; height:auto; border:0;" />
            </td>
          </tr>

          <!-- FAIXA DE STATUS PRINCIPAL -->
          <tr>
            <td bgcolor="$bannerBg" style="background-color:$bannerBg; color:#ffffff; padding:13px 28px; font-weight:800; font-size:14.5px; letter-spacing:0.5px; text-transform:uppercase;">
              &#9679; $statusTitle
            </td>
          </tr>

          <!-- TOPO v2.2.61: 3 RESPOSTAS ANTES DO DETALHE TECNICO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:18px 28px 6px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#0f172a" style="background-color:#0f172a; border:1px solid #334155; border-left:6px solid $topoCor; border-radius:8px;">
                <tr><td style="padding:14px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE ACONTECEU</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:#ffffff; font-size:16px; line-height:1.5;">$topoAconteceu</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O BACKUP EST&Aacute; SEGURO?</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:$topoSeguroCor; font-size:16px; line-height:1.5;">$topoSeguro</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE FAZER AGORA</td></tr>
                <tr><td style="padding:0 18px 14px 18px; color:#ffffff; font-size:16px; line-height:1.5;">$topoFazer</td></tr>
                $(if ($topoNota) { "<tr><td style='padding:0 18px 14px 18px; color:#94a3b8; font-size:12.5px; font-style:italic;'>$topoNota</td></tr>" })
                $(if ($suprimidosHoje -gt 0) { "<tr><td style='padding:0 18px 14px 18px; color:#94a3b8; font-size:12.5px; font-style:italic;'>Outros $suprimidosHoje aviso(s) foram segurados pelo limite di&aacute;rio de e-mails deste servidor (est&atilde;o no log da rotina).</td></tr>" })
              </table>
            </td>
          </tr>

          <!-- CARD 1: DADOS DO CLIENTE & ACESSO RAPIDO DO SUPORTE -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:18px 28px 8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 1. DADOS DO CLIENTE E ACESSO REMOTO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px;">
                    <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="font-size:14px; color:#ffffff;">
                      <tr>
                        <td width="36%" bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Cliente / Motel:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-weight:800; color:#ffffff; font-size:16px;">$clientNameHtml</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Nome do Servidor:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-weight:700; color:#38bdf8; font-size:14.5px;">$hostName</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">AnyDesk ID:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0;">$($remoteBadges.AnyDesk)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">TeamViewer ID:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0;">$($remoteBadges.TeamViewer)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Data e Hor&aacute;rio:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#cbd5e1; font-size:13.5px;">$timestampNow</td>
                      </tr>
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 2: RESUMO DO BACKUP E ARMAZENAMENTO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#34d399; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 2. RESUMO DO BACKUP E ESPA&Ccedil;O EM DISCO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px;">
                    <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="font-size:14px; color:#e2e8f0;">
                      <tr>
                        <td width="38%" bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Rotina / Tarefa:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-weight:800; color:#ffffff; font-size:15px;">$TaskNameHtml $taskBadgeHtml</td>
                      </tr>
                      $(if ($DurationStr) {
                      "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;'>Tempo Total:</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; font-weight:800; color:#38bdf8; font-size:15.5px;'>$(ConvertTo-HtmlSafe $DurationStr)</td>
                      </tr>"
                      })
                      $gbakZipRowHtml
                      $(if ($DbPath) {
                      "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;'>Banco do Sismotel:</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-size:13.5px; color:#cbd5e1;'>$DbPath $(if ($DbSize) { "<span style='color:#94a3b8; font-size:12.5px;'>($(ConvertTo-HtmlSafe $DbSize) MB)</span>" })</td>
                      </tr>"
                      })
                      $(if ($FbkSize) {
                      "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;'>Tamanho antes de compactar:</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-size:14px; color:#cbd5e1;'>$(ConvertTo-HtmlSafe $FbkSize) MB</td>
                      </tr>"
                      })
                      $(if ($ZipSize) {
                      "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;'>Arquivo de Backup (.GZ):</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; font-weight:800; color:#34d399; font-size:15px;'>$(if ($ZipFileLeafHtml) { "<span style='font-family:Consolas,monospace; font-size:13.5px; color:#e2e8f0; margin-right:6px;'>$ZipFileLeafHtml</span>" })$(ConvertTo-HtmlSafe $ZipSize) MB $(if ($CompressionRatio) { "<span style='margin-left:6px; font-size:12.5px; color:#a7f3d0; font-weight:700; background-color:#064e3b; padding:3px 8px; border-radius:4px; border:1px solid #059669;'>$(ConvertTo-HtmlSafe $CompressionRatio)</span>" })</td>
                      </tr>"
                      })
                      $(if ($FreeSpaceInfoHtml) {
                      "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;'>Espa&ccedil;o Livre no Disco:</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-size:13.5px; color:#cbd5e1;'>$FreeSpaceInfoHtml</td>
                      </tr>"
                      })
                      $(if ($SuccessDests -and $SuccessDests.Count -gt 0) {
                      $dListHtml = ""
                      foreach ($sd in $SuccessDests) {
                          $dListHtml += "<div style='margin-bottom:4px;'>&#10004; $sd</div>"
                      }
                      "<tr>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;' valign='top'>Salvo com Sucesso em:</td>
                        <td bgcolor='#1e293b' style='background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-size:13px; color:#34d399;'>$dListHtml</td>
                      </tr>"
                      })
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 3: DETALHES DE ERRO & CHECKLIST DO SUPORTE (SE FALHA CRITICA) -->
          $(if (($Status -eq "AVISO_HARDWARE" -and $PreventiveAudit) -or $Status -eq "AVISO_ENERGIA" -or $Status -eq "AVISO_ESPACO") {
          $preventivoHtml
          } elseif (($Status -eq "FALHA" -or $Status -eq "AVISO" -or $Status -eq "AVISO_HARDWARE") -and $BodyDetails) {
          $erroHtml
          })

          <!-- CARD 4: AVISO DE DESTINO EXTERNO / TERMINAL EM REDE NAO LOCALIZADO -->
          $(if ($WarningDests -and $WarningDests.Count -gt 0) {
          $wListHtml = ""
          foreach ($wd in $WarningDests) {
              $wListHtml += "<div style='margin-bottom:4px; font-weight:700;'>&#9888; $wd</div>"
          }
          "<tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <div style='background-color:#451a03; border:1px solid #78350f; border-left:4px solid #f59e0b; border-radius:8px; padding:16px; font-size:14px; color:#fde68a; line-height:1.65;'>
                <strong style='color:#fbbf24; font-size:15px;'>&#9888; COMPUTADOR EXTERNO N&Atilde;O RESPONDEU NA REDE:</strong><br/>
                <div style='margin-top:8px; color:#fef3c7;'>O backup principal no servidor foi salvo com <strong>100% de sucesso</strong>, mas n&atilde;o foi poss&iacute;vel enviar a c&oacute;pia extra para:</div>
                <div style='margin:10px 0; padding:10px 14px; background-color:#1e140a; border:1px solid #b45309; border-radius:6px; font-family:Consolas,monospace; font-size:13.5px; color:#fef08a;'>$wListHtml</div>
                <div style='margin-top:8px; font-size:13.5px; color:#cbd5e1;'>
                  <strong style='color:#fbbf24;'>O que costuma causar isso:</strong>
                  <ul style='margin:6px 0 0 18px; padding:0; color:#fde68a;'>
                    <li style='margin-bottom:4px;'><strong>Computador Desligado:</strong> O computador de destino est&aacute; desligado, em modo de espera ou com cabo de rede solto.</li>
                    <li style='margin-bottom:4px;'><strong>Pasta N&atilde;o Compartilhada:</strong> O computador foi formatado/trocado e a pasta de backup precisa ser compartilhada novamente.</li>
                    <li><strong>Falta de Permiss&atilde;o:</strong> Libere permiss&atilde;o de grava&ccedil;&atilde;o (Modificar) nas abas Compartilhamento e Seguran&ccedil;a da pasta.</li>
                  </ul>
                </div>
              </div>
            </td>
          </tr>"
          })

          <!-- CARD 5: RESTABELECIMENTO OPERACIONAL (SE RECUPERADO) -->
          $(if ($isRecovery) {
          "<tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px;'>
              <div style='background-color:#064e3b; border:1px solid #065f46; border-left:4px solid #10b981; border-radius:8px; padding:16px; font-size:14px; color:#a7f3d0; line-height:1.65;'>
                <strong style='color:#34d399; font-size:15px;'>&#10004; TUDO VOLTOU AO NORMAL:</strong><br/>
                <div style='margin-top:6px;'>O backup deste servidor voltou a funcionar normalmente. Os avisos anteriores foram encerrados e a prote&ccedil;&atilde;o autom&aacute;tica segue ativa.</div>
              </div>
            </td>
          </tr>"
          })

          <!-- RODAPE CORPORATIVO -->
          <tr>
            <td bgcolor="#0a0e17" style="background-color:#0a0e17; padding:18px 28px; border-top:1px solid #1f2937; text-align:center;">
              <p style="margin:0; font-size:12.5px; color:#94a3b8; font-weight:600;">
                MEC Shield Enterprise v$($script:EngineVersion) &bull; FIBS Prote&ccedil;&atilde;o 24/7 &bull; Desenvolvido por Rodrigo
              </p>
              <p style="margin:5px 0 0 0; font-size:11.5px; color:#64748b;">
                Powered by MEC Tecnologias Corporativas &bull; Central de Monitoramento Cont&iacute;nuo
              </p>
            </td>
          </tr>

        </table>
      </td>
    </tr>
  </table>
</body>
</html>
"@

        $mail = New-Object System.Net.Mail.MailMessage
        $mail.From = New-Object System.Net.Mail.MailAddress($sender, "MEC Shield - Protecao 24/7", [System.Text.Encoding]::UTF8)
        # Aceita varios destinatarios separados por ; ou , (antes, um unico valor com
        # separador lancava excecao e derrubava a notificacao inteira).
        foreach ($dest in ($recipient -split '[;,]')) {
            $d = $dest.Trim()
            if (-not [string]::IsNullOrWhiteSpace($d)) {
                try { $mail.To.Add($d) } catch { Log-Message "Aviso: destinatario invalido ignorado: '$d'" }
            }
        }
        if ($mail.To.Count -eq 0) { Log-Message "ERRO: nenhum destinatario valido em '$recipient'. E-mail nao enviado."; return }
        if ([string]::IsNullOrWhiteSpace($assunto)) { $assunto = "[MEC Shield] $SubjectInfo" }
        $mail.Subject = "$assunto - $clientName ($hostName)"
        $mail.SubjectEncoding = [System.Text.Encoding]::UTF8
        $mail.BodyEncoding = [System.Text.Encoding]::UTF8
        $mail.HeadersEncoding = [System.Text.Encoding]::UTF8

        $ct = New-Object System.Net.Mime.ContentType("text/html; charset=utf-8")
        $altView = [System.Net.Mail.AlternateView]::CreateAlternateViewFromString($htmlBody, [System.Text.Encoding]::UTF8, $ct.MediaType)
        $altView.ContentType = $ct

        $bannerPath = Get-BestBannerPath -preferredType $bannerType
        if ($bannerPath -and (Test-Path $bannerPath)) {
            $res = New-Object System.Net.Mail.LinkedResource($bannerPath, "image/png")
            $res.ContentId = "mec_header"
            $altView.LinkedResources.Add($res)
        }
        $mail.AlternateViews.Add($altView)

        # Parte texto puro (v2.2.61): as mesmas 3 respostas do topo + o detalhe tecnico.
        $txt = @()
        $txt += "MEC Shield - $statusTitle"
        $txt += ""
        $txt += "O QUE ACONTECEU"
        $txt += (ConvertTo-MailPlainText -Html $topoAconteceu)
        $txt += ""
        $txt += "O BACKUP ESTA SEGURO?"
        $txt += (ConvertTo-MailPlainText -Html $topoSeguro)
        $txt += ""
        $txt += "O QUE FAZER AGORA"
        $txt += (ConvertTo-MailPlainText -Html $topoFazer)
        if ($topoNota) { $txt += ""; $txt += (ConvertTo-MailPlainText -Html $topoNota) }
        if ($suprimidosHoje -gt 0) { $txt += "Outros $suprimidosHoje aviso(s) foram segurados pelo limite diario de e-mails deste servidor." }
        $txt += ""
        $txt += "Cliente: $clientName | Servidor: $hostName | Tarefa: $TaskName | $timestampNow"
        $txt += "AnyDesk: $(ConvertTo-MailPlainText -Html $anyDeskId) | TeamViewer: $(ConvertTo-MailPlainText -Html $teamViewerId)"
        if ($Status -ne "RESOLVIDO" -and -not [string]::IsNullOrWhiteSpace($bodyDetailsRaw)) {
            $detTxt = $bodyDetailsRaw
            if ($detTxt.Length -gt 8000) { $detTxt = $detTxt.Substring(0, 8000) + " [...]" }
            $txt += ""
            $txt += "DETALHE TECNICO (para o suporte):"
            $txt += $detTxt
        }
        $txt += ""
        $txt += "MEC Shield Enterprise v$($script:EngineVersion) - mensagem automatica, nao responda."
        Add-MecMailDeliverability -Mail $mail -Sender $sender -HtmlBody $htmlBody -PlainText ($txt -join "`r`n")

        Send-MailWithRetry -Mail $mail -SmtpServer $smtpServer -Port $port -UseSsl $useSsl -Pref $pref -Essential:$essencial
        try { $mail.Dispose() } catch {}

        if ($global:mailSent) {
            Log-Message "E-mail de notificacao ($subjectTag) enviado com sucesso para: $recipient"
            if ($Status -eq "FALHA") {
                $state.LastFailureAlert = (Get-Date).ToString("o")
                $state.FailureAlertsSent = [int]$state.FailureAlertsSent + 1
                Save-TaskNotificationState -TaskName $TaskName -State $state
                $proximo = Get-FailureAlertIntervalHours -Sent ([int]$state.FailureAlertsSent) -CooldownHours $cooldownHours
                Log-Message "Cooldown anti-flood armado (a partir da entrega confirmada): proximo lembrete desta falha so apos ${proximo}h."
            } elseif ($Status -eq "RESOLVIDO") {
                Save-TaskNotificationState -TaskName $TaskName -State $state
            } elseif ($Status -eq "AVISO") {
                $state.LastConfigWarning = (Get-Date).ToString("o")
                Save-TaskNotificationState -TaskName $TaskName -State $state
            } elseif ($Status -eq "AVISO_ENERGIA") {
                $state.PwrSent = $hwOrdem
                $state.PwrLast = (Get-Date).ToString("o")
                $state.PwrSeverity = [Math]::Max(1, [Math]::Min(2, $AlertSeverity))
                $state.PwrCount = $AlertMetric
                Save-TaskNotificationState -TaskName $TaskName -State $state
                Log-Message "Aviso de desligamentos inesperados $hwOrdem de 2 enviado (no maximo 2 por problema; so volta se piorar)."
            } elseif ($Status -eq "AVISO_ESPACO") {
                $state.LowSpaceSent = $hwOrdem
                $state.LowSpaceLast = (Get-Date).ToString("o")
                $state.LowSpaceSeverity = [Math]::Max(1, [Math]::Min(2, $AlertSeverity))
                $state.LowSpaceMetric = $AlertMetric
                Save-TaskNotificationState -TaskName $stateTaskKey -State $state
                $proxTxt = if ($hwOrdem -le 1) { "ultimo lembrete em 7 dias se nada mudar" } else { "nao repete mais; so avisa de novo se piorar" }
                Log-Message "Aviso preventivo de espaco em disco $hwOrdem de 2 enviado ($proxTxt)."
            } elseif ($Status -eq "AVISO_HARDWARE" -and $PreventiveAudit) {
                $state.PrevDiskSent = $hwOrdem
                $state.PrevDiskLast = (Get-Date).ToString("o")
                $state.PrevDiskSeverity = [Math]::Max(1, [Math]::Min(2, $AlertSeverity))
                $state.PrevDiskSectors = $AlertMetric
                Save-TaskNotificationState -TaskName $TaskName -State $state
                $proxTxt = if ($hwOrdem -le 1) { "ultimo lembrete em 7 dias se nada mudar" } else { "nao repete mais; so avisa de novo se piorar" }
                Log-Message "Aviso preventivo de disco $hwOrdem de 2 enviado ($proxTxt)."
            } elseif ($Status -eq "AVISO_HARDWARE") {
                $state.LastHardwareWarning = (Get-Date).ToString("o")
                $state.HwLastWarning = $state.LastHardwareWarning
                $state.HwWarningsSent = [Math]::Min(3, $hwOrdem)
                Save-TaskNotificationState -TaskName $TaskName -State $state
                Log-Message "Aviso de hardware $([Math]::Min(3, $hwOrdem)) de 3 enviado (escada: +3 dias, +7 dias, depois silencio; lembrete a cada 30 dias)."
            }
        } elseif ($global:mailSuppressedByBudget) {
            Log-Message "Aviso segurado pelo limite diario de e-mails. O cooldown nao foi armado: a proxima rotina tenta de novo."
        } else {
            Log-Message "ATENCAO: o e-mail de notificacao NAO pode ser entregue. O cooldown nao sera armado, para que a proxima rotina tente avisar novamente."
        }
    } catch {
        Log-Message "Aviso: Falha ao enviar e-mail de notificacao: $_"
    }
}

function Get-ServerStorageSummaryForEmail {
    $dbInfoHtml = ""
    $disksHtml = ""
    try {
        # 1. Identifica os bancos de dados configurados nas tarefas e seus tamanhos reais
        $seenDbs = @()
        $dbLines = @()
        if ($null -ne $global:configData -and $null -ne $global:configData.Tasks) {
            foreach ($tk in @($global:configData.Tasks)) {
                $pDb = if (-not [string]::IsNullOrWhiteSpace($tk.DbPath)) { "$($tk.DbPath)".Trim() } elseif ($null -ne $global:configData.Preferences -and -not [string]::IsNullOrWhiteSpace($global:configData.Preferences.DbPath)) { "$($global:configData.Preferences.DbPath)".Trim() } else { "" }
                if ([string]::IsNullOrWhiteSpace($pDb) -or ($seenDbs -contains $pDb.ToUpperInvariant())) { continue }
                $seenDbs += $pDb.ToUpperInvariant()
                $pDbSafe = ConvertTo-HtmlSafe $pDb
                if (Test-Path $pDb) {
                    try {
                        $fItem = Get-Item $pDb -ErrorAction Stop
                        $szMB = [Math]::Round($fItem.Length / 1MB, 1)
                        $szTxt = if ($szMB -ge 1024) { "$([Math]::Round($fItem.Length / 1GB, 2)) GB ($szMB MB)" } else { "$szMB MB" }
                        $dbLines += "<div style='margin-bottom:4px;'><span style='color:#34d399; font-weight:700;'>&#10004; Localizado:</span> <code style='color:#f8fafc; font-family:Consolas,monospace; font-size:12.5px;'>$pDbSafe</code> <span style='display:inline-block; margin-left:6px; padding:2px 7px; border-radius:4px; background-color:#064e3b; color:#a7f3d0; font-size:11.5px; font-weight:700;'>Tamanho atual: $szTxt</span></div>"
                    } catch {
                        $dbLines += "<div style='margin-bottom:4px;'><code style='color:#f8fafc; font-family:Consolas,monospace; font-size:12.5px;'>$pDbSafe</code></div>"
                    }
                } else {
                    $dbLines += "<div style='margin-bottom:4px;'><code style='color:#cbd5e1; font-family:Consolas,monospace; font-size:12.5px;'>$pDbSafe</code></div>"
                }
            }
        }
        if ($dbLines.Count -eq 0 -and $null -ne $global:configData -and $null -ne $global:configData.Preferences -and -not [string]::IsNullOrWhiteSpace($global:configData.Preferences.DbPath)) {
            $pDb = "$($global:configData.Preferences.DbPath)".Trim()
            $pDbSafe = ConvertTo-HtmlSafe $pDb
            if (Test-Path $pDb) {
                try {
                    $fItem = Get-Item $pDb -ErrorAction Stop
                    $szMB = [Math]::Round($fItem.Length / 1MB, 1)
                    $dbLines += "<div><span style='color:#34d399; font-weight:700;'>&#10004; Localizado:</span> <code style='color:#f8fafc; font-family:Consolas,monospace; font-size:12.5px;'>$pDbSafe</code> <span style='color:#a7f3d0; font-weight:700;'>($szMB MB)</span></div>"
                } catch {
                    $dbLines += "<div><code style='color:#f8fafc; font-family:Consolas,monospace; font-size:12.5px;'>$pDbSafe</code></div>"
                }
            } else {
                $dbLines += "<div><code style='color:#cbd5e1; font-family:Consolas,monospace; font-size:12.5px;'>$pDbSafe</code></div>"
            }
        }
        if ($dbLines.Count -gt 0) {
            $dbInfoHtml = ($dbLines -join "")
        } else {
            $dbInfoHtml = "<span style='color:#94a3b8;'>Caminho padrao do Sismotel</span>"
        }

        # 2. Lista os discos (HDs / SSDs / Unidades) detectados no servidor com espaco livre e saude SMART
        $smartMap = @{}
        try { $smartMap = Get-SmartPredictFailureMap } catch {}
        $driveRows = @()
        $allDrives = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and ($_.DriveType -eq [System.IO.DriveType]::Fixed -or $_.DriveType -eq [System.IO.DriveType]::Removable) })
        foreach ($drv in $allDrives) {
            try {
                $root = "$($drv.Name)"
                $freeGB = [Math]::Round($drv.AvailableFreeSpace / 1GB, 1)
                $totalGB = [Math]::Round($drv.TotalSize / 1GB, 1)
                if ($totalGB -le 0) { continue }
                $pctFree = [Math]::Round(($drv.AvailableFreeSpace / [double]$drv.TotalSize) * 100, 0)
                $volLabel = if (-not [string]::IsNullOrWhiteSpace($drv.VolumeLabel)) { ConvertTo-HtmlSafe "$($drv.VolumeLabel)" } else { "Disco Local" }
                $isGDrive = $false
                try { $isGDrive = (Test-IsGoogleDrivePath -Path $root) } catch {}
                if ($isGDrive) { $volLabel = "Google Drive" }

                $physModel = ""
                $smartBadge = "<span style='display:inline-block; padding:2px 7px; border-radius:4px; background-color:#064e3b; color:#6ee7b7; font-size:11px; font-weight:700;'>Disco Saud&aacute;vel</span>"
                try {
                    $phys = Get-PhysicalDiskOfPath -Path $root
                    if ($null -ne $phys -and -not [string]::IsNullOrWhiteSpace($phys.Model)) {
                        $physModel = ConvertTo-HtmlSafe "$($phys.Model)".Trim()
                        $smFail = Test-SmartPredictFailure -Disk $phys -Map $smartMap
                        if ($smFail -eq $true) {
                            $smartBadge = "<span style='display:inline-block; padding:2px 7px; border-radius:4px; background-color:#7f1d1d; color:#fecaca; font-size:11px; font-weight:700;'>&#9888; Alerta SMART no HD</span>"
                        }
                    }
                } catch {}

                $spaceColor = if ($freeGB -lt 8) { "#f87171" } elseif ($freeGB -lt 20) { "#fbbf24" } else { "#34d399" }
                $modelTxt = if ($physModel) { " &bull; <span style='color:#94a3b8; font-size:12px;'>$physModel</span>" } else { "" }

                $driveRows += @"
                <tr>
                  <td bgcolor="#1e293b" style="padding:10px 12px; border-bottom:1px solid #334155; background-color:#1e293b;">
                    <div style="display:flex; justify-content:space-between; align-items:center;">
                      <div>
                        <strong style="color:#38bdf8; font-family:Consolas,monospace; font-size:14px;">$(ConvertTo-HtmlSafe $root)</strong>
                        <span style="color:#e2e8f0; font-weight:600; font-size:13px; margin-left:4px;">($volLabel)</span>$modelTxt
                      </div>
                    </div>
                    <div style="margin-top:4px; font-size:12.5px; color:#cbd5e1;">
                      Espa&ccedil;o Livre: <strong style="color:$spaceColor; font-size:13.5px;">$freeGB GB livres</strong> de $totalGB GB ($pctFree% livre) &nbsp;$smartBadge
                    </div>
                  </td>
                </tr>
"@
            } catch {}
        }
        if ($driveRows.Count -gt 0) {
            $disksHtml = ($driveRows -join "")
        } else {
            $disksHtml = "<tr><td bgcolor='#1e293b' style='padding:12px; color:#94a3b8; font-size:13px;'>Informacoes de disco indisponiveis no momento.</td></tr>"
        }
    } catch {
        if ([string]::IsNullOrWhiteSpace($dbInfoHtml)) { $dbInfoHtml = "<span style='color:#94a3b8;'>Padrao Sismotel</span>" }
        if ([string]::IsNullOrWhiteSpace($disksHtml)) { $disksHtml = "<tr><td bgcolor='#1e293b' style='padding:12px; color:#94a3b8; font-size:13px;'>Leitura de disco concluida.</td></tr>" }
    }
    return (New-Object PSObject -Property @{
        DbInfoHtml = $dbInfoHtml
        DisksHtml  = $disksHtml
    })
}

function Send-WelcomeEmail {
    try {
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) { return }
        $pref = $global:configData.Preferences
        $smtpServer = $pref.SmtpServer
        $recipient = $pref.RecipientEmail
        $sender = $pref.SenderEmail
        
        if ([string]::IsNullOrWhiteSpace($smtpServer) -or [string]::IsNullOrWhiteSpace($recipient) -or [string]::IsNullOrWhiteSpace($sender)) {
            return
        }

        $hostName = $env:COMPUTERNAME
        $port = if ($pref.SmtpPort -gt 0) { [int]$pref.SmtpPort } else { 587 }
        $useSsl = if ($null -ne $pref.SmtpUseSsl) { [bool]$pref.SmtpUseSsl } else { $false }
        $clientName = if (-not [string]::IsNullOrWhiteSpace($pref.ClientName)) { $pref.ClientName } else { "CLIENTE SISMOTEL" }
        $clientNameHtml = ConvertTo-HtmlSafe $clientName
        $anyDeskId = if (-not [string]::IsNullOrWhiteSpace($pref.AnyDeskId)) { $pref.AnyDeskId } else { "N&atilde;o configurado" }
        $teamViewerId = if (-not [string]::IsNullOrWhiteSpace($pref.TeamViewerId)) { $pref.TeamViewerId } else { "N&atilde;o configurado" }
        $remoteBadges = Get-RemoteBadgesHtml -anyDeskId $anyDeskId -teamViewerId $teamViewerId
        $timestampNow = Get-Date -Format 'dd/MM/yyyy HH:mm:ss'

        $srvInventory = Get-ServerStorageSummaryForEmail
        $retentionCount = if ($pref.MaxBackupsToKeep -gt 0) { [int]$pref.MaxBackupsToKeep } else { 30 }

        # v2.2.79: check-up do servidor na instalacao (discos, temperatura, desligamentos,
        # espaco, memoria) + historicos iniciais em logs\ para acompanhar dali em diante.
        $checkupHtml = ""
        try {
            $tk1 = @($global:configData.Tasks) | Where-Object { $null -ne $_ } | Select-Object -First 1
            $dbChk = if ($null -ne $tk1) { "$($tk1.DatabasePath)" } else { "" }
            $destChk = @()
            foreach ($tk in @($global:configData.Tasks)) { if ($null -ne $tk -and $null -ne $tk.Destinations) { $destChk += @($tk.Destinations) } }
            $cdiChk = @(Get-CrystalDiskInfoReport | Where-Object { $null -ne $_ })
            $deslChk = @(Get-ShutdownHistory -Days 30)
            Write-DiskHealthHistory -Disks $cdiChk
            Write-ShutdownHistory -Records $deslChk
            $checkupHtml = Get-ServerCheckupHtml -DbPath $dbChk -Destinations $destChk -CdiDisks $cdiChk -ShutdownRecords $deslChk
        } catch {}
        if ([string]::IsNullOrWhiteSpace($checkupHtml)) { $checkupHtml = "<div style='color:#94a3b8;'>Check-up indispon&iacute;vel agora. O MEC Shield analisa o servidor toda madrugada.</div>" }
        $benef = @(
            @("&#128190;", "Backup autom&aacute;tico sem travar a recep&ccedil;&atilde;o", "Roda como servi&ccedil;o do Windows, em modo leve, mesmo sem ningu&eacute;m logado."),
            @("&#9989;", "Cada c&oacute;pia &eacute; conferida", "O arquivo salvo &eacute; comparado com o banco original. C&oacute;pia com diferen&ccedil;a &eacute; descartada e refeita."),
            @("&#128269;", "Teste de restaura&ccedil;&atilde;o toda madrugada (03:30)", "Restaura o &uacute;ltimo backup numa pasta separada para provar que ele abre sem erro."),
            @("&#128737;", "Vigia a sa&uacute;de do servidor", "Discos (CrystalDiskInfo: sa&uacute;de, temperatura, setores com defeito) e desligamentos inesperados (falta de energia, fonte, tela azul)."),
            @("&#128200;", "Espa&ccedil;o sempre controlado", "Apaga os backups mais antigos sozinho e nunca deixa o disco do Sismotel com menos de 8 GB livres."),
            @("&#127760;", "C&oacute;pia extra em outro lugar", "Outro computador da rede ou Google Drive, com 3 formas de acesso e c&oacute;pia reserva se o destino estiver desligado."),
            @("&#128276;", "S&oacute; avisa quando precisa", "E-mail claro com a causa e o passo a passo. Cada problema gera no m&aacute;ximo 2 avisos, sem repeti&ccedil;&atilde;o."),
            @("&#11014;", "Atualiza&ccedil;&atilde;o autom&aacute;tica e segura", "Recebe melhorias sozinho, com atualiza&ccedil;&otilde;es assinadas digitalmente pela MEC.")
        )
        $beneficiosHtml = "<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%'>"
        foreach ($b in $benef) {
            $beneficiosHtml += "<tr><td width='40' valign='top' style='padding:8px 0; font-size:22px; line-height:1;'>$($b[0])</td><td valign='top' style='padding:8px 0; border-bottom:1px solid #334155;'><div style='color:#ffffff; font-weight:800; font-size:14px;'>$($b[1])</div><div style='color:#cbd5e1; font-size:13px; line-height:1.5;'>$($b[2])</div></td></tr>"
        }
        $beneficiosHtml += "</table>"

        $tasksHtml = ""
        $tasksArr = @()
        if ($null -ne $global:configData.Tasks) { $tasksArr = @($global:configData.Tasks) }
        if ($tasksArr.Count -gt 0) {
            foreach ($t in $tasksArr) {
                $tName = ConvertTo-HtmlSafe "$($t.TaskName)"
                $tTime = if ($null -ne $t.SelectedHours -and @($t.SelectedHours).Count -gt 0) {
                    ((@($t.SelectedHours) | ForEach-Object { "{0:D2}:00" -f [int]$_ }) -join ", ")
                } elseif ($t.BackupTime) {
                    ConvertTo-HtmlSafe "$($t.BackupTime)"
                } else {
                    "Autom&aacute;tico ao longo do dia"
                }
                $tNetTerm = if (-not [string]::IsNullOrWhiteSpace($t.NetworkTerminalName)) { ConvertTo-HtmlSafe "$($t.NetworkTerminalName)" } else { "No pr&oacute;prio servidor" }
                $tRet = if ($t.RetentionCount -gt 0) { [int]$t.RetentionCount } else { $retentionCount }
                $tDestList = ""
                if ($null -ne $t.Destinations) {
                    foreach ($d in @($t.Destinations)) {
                        if (-not [string]::IsNullOrWhiteSpace($d)) {
                            $dTrim = "$d".Trim()
                            $tipoDest = if ($dTrim.StartsWith("\\")) { "<span style='color:#fbbf24; font-size:11px; font-weight:700;'>[Computador na Rede]</span>" } elseif (Test-IsGoogleDrivePath -Path $dTrim) { "<span style='color:#60a5fa; font-size:11px; font-weight:700;'>[Google Drive]</span>" } else { "<span style='color:#34d399; font-size:11px; font-weight:700;'>[Pasta Local no Servidor]</span>" }
                            $tDestList += "<div style='margin-top:3px;'><span style='color:#38bdf8; font-family:Consolas,monospace; font-size:12px;'>&bull; $(ConvertTo-HtmlSafe $dTrim)</span> $tipoDest</div>"
                        }
                    }
                }
                if ([string]::IsNullOrWhiteSpace($tDestList)) { $tDestList = "<span style='color:#94a3b8; font-style:italic;'>Pasta padr&atilde;o no servidor</span>" }
                
                $tasksHtml += @"
                <tr>
                  <td bgcolor="#1e293b" style="padding:14px 16px; border-bottom:1px solid #334155; background-color:#1e293b;">
                    <div style="color:#10b981; font-weight:800; font-size:15px; margin-bottom:6px;">&#128194; $tName</div>
                    <div style="color:#cbd5e1; font-size:13px; line-height:1.65;">
                      <span style="color:#94a3b8; font-weight:600;">Hor&aacute;rios do Backup:</span> <strong style="color:#ffffff;">$tTime</strong><br/>
                      <span style="color:#94a3b8; font-weight:600;">Computador Externo / Identifica&ccedil;&atilde;o:</span> <span style="color:#f1f5f9;">$tNetTerm</span> &bull;
                      <span style="color:#94a3b8; font-weight:600;">Limpeza Autom&aacute;tica:</span> <span style="color:#a7f3d0;">mant&eacute;m as &uacute;ltimas $tRet c&oacute;pias</span><br/>
                      <span style="color:#94a3b8; font-weight:600;">Onde os arquivos s&atilde;o salvos:</span>
                      $tDestList
                    </div>
                  </td>
                </tr>
"@
            }
        } else {
            $tasksHtml = @"
            <tr><td bgcolor="#1e293b" style="padding:16px; color:#94a3b8; text-align:center; font-style:italic;">Nenhuma tarefa configurada no momento.</td></tr>
"@
        }

        $htmlBody = @"
<!DOCTYPE html>
<html lang="pt-BR">
<head>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>MEC Shield Enterprise - Instala&ccedil;&atilde;o Conclu&iacute;da</title>
</head>
<body bgcolor="#090d16" style="margin:0; padding:0; background-color:#090d16; font-family:'Segoe UI', -apple-system, BlinkMacSystemFont, Roboto, Helvetica, Arial, sans-serif; color:#f8fafc;">
  <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#090d16" style="background-color:#090d16; padding:25px 10px;">
    <tr>
      <td align="center">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#111827" style="background-color:#111827; max-width:660px; border-radius:12px; overflow:hidden; border:1px solid #1e293b; box-shadow:0 20px 25px -5px rgba(0, 0, 0, 0.7);">
          
          <!-- BANNER OFICIAL MEC -->
          <tr>
            <td align="center" bgcolor="#0f172a" style="background-color:#0f172a; padding:0; margin:0; line-height:0;">
              <img src="cid:mec_header" alt="MEC Shield Enterprise" width="660" style="display:block; width:100%; max-width:660px; height:auto; border:0;" />
            </td>
          </tr>

          <!-- FAIXA DE STATUS PRINCIPAL -->
          <tr>
            <td bgcolor="#10b981" style="background-color:#10b981; padding:13px 28px; color:#ffffff; font-size:14.5px; font-weight:800; letter-spacing:0.5px; text-transform:uppercase;">
              &#9679; INSTALA&Ccedil;&Atilde;O CONCLU&Iacute;DA &bull; BACKUP AUTOM&Aacute;TICO ATIVADO NO SERVIDOR
            </td>
          </tr>

          <!-- RESUMO SIMPLES E DIRETO NO TOPO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:18px 28px 8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#0f172a" style="background-color:#0f172a; border:1px solid #334155; border-left:6px solid #10b981; border-radius:8px;">
                <tr><td style="padding:14px 18px 2px 18px; color:#34d399; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE FOI FEITO AGORA</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:#ffffff; font-size:15.5px; line-height:1.5;">O novo <strong>MEC Shield Enterprise (v$($script:EngineVersion))</strong> foi instalado no servidor <strong>$hostName</strong> e j&aacute; est&aacute; protegendo o banco de dados do <strong>Sismotel</strong> automaticamente.</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#38bdf8; font-size:12px; font-weight:800; letter-spacing:0.6px;">COMO FUNCIONA NO DIA A DIA</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:#e2e8f0; font-size:14.5px; line-height:1.5;">O backup roda sozinho em segundo plano (mesmo sem ningu&eacute;m logado no Windows) e <strong>n&atilde;o trava o Sismotel na recep&ccedil;&atilde;o</strong>. Tamb&eacute;m controla o espa&ccedil;o livre do HD apagando os arquivos mais antigos automaticamente.</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#fbbf24; font-size:12px; font-weight:800; letter-spacing:0.6px;">QUANDO VOC&Ecirc; RECEBER&Aacute; NOVOS E-MAILS?</td></tr>
                <tr><td style="padding:0 18px 14px 18px; color:#e2e8f0; font-size:14.5px; line-height:1.5;"><strong>Somente se acontecer algum problema</strong> (ex.: falha ao salvar o backup, HD ficando cheio ou com defeito, servidor desligando sozinho, computador externo desligado h&aacute; mais de 24 horas). Cada problema gera no m&aacute;ximo 2 avisos. Quando tudo est&aacute; bem, o sistema trabalha em sil&ecirc;ncio.</td></tr>
              </table>
            </td>
          </tr>

          <!-- CARD 1: DADOS DO CLIENTE & ACESSO REMOTO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 1. DADOS DO CLIENTE E ACESSO REMOTO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px;">
                    <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="font-size:14px; color:#ffffff;">
                      <tr>
                        <td width="36%" bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Cliente / Motel:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-weight:800; color:#ffffff; font-size:16px;">$clientNameHtml</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Nome do Servidor:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-weight:700; color:#38bdf8; font-size:14.5px;">$hostName</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">AnyDesk ID:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0;">$($remoteBadges.AnyDesk)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">TeamViewer ID:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0;">$($remoteBadges.TeamViewer)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Data da Instala&ccedil;&atilde;o:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#cbd5e1; font-size:13.5px;">$timestampNow</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Vers&atilde;o Instalada:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#34d399; font-weight:700; font-size:13.5px;">v$($script:EngineVersion) &bull; MEC Shield Enterprise</td>
                      </tr>
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 2 (v2.2.79): CHECK-UP DO SERVIDOR NA INSTALACAO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 2. CHECK-UP DO SERVIDOR ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px;">
                    $checkupHtml
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 3: BANCO DE DADOS E HDs DETECTADOS NO SERVIDOR -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#a78bfa; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 3. HDs, ESPA&Ccedil;O LIVRE E BANCO DE DADOS DETECTADOS ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:14px 16px; border-bottom:1px solid #334155;">
                    <div style="color:#94a3b8; font-size:12px; font-weight:700; text-transform:uppercase; margin-bottom:6px;">Banco de Dados do Sismotel Protegido:</div>
                    $($srvInventory.DbInfoHtml)
                  </td>
                </tr>
                $($srvInventory.DisksHtml)
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:10px 16px; color:#94a3b8; font-size:12px; line-height:1.5;">
                    &#128737; <strong>Prote&ccedil;&atilde;o autom&aacute;tica de espa&ccedil;o:</strong> O sistema preserva sempre pelo menos <strong>8 GB livres</strong> no disco onde roda o Sismotel e <strong>5 GB livres</strong> nos demais discos, limpando backups antigos antes que o HD encha.
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 3: TAREFAS E HORARIOS CONFIGURADOS -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#34d399; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 4. ROTINAS DE BACKUP CONFIGURADAS NESTE SERVIDOR ]</span>
                  </td>
                </tr>
                $tasksHtml
              </table>
            </td>
          </tr>

          <!-- CARD 5 (v2.2.79): O QUE O MEC SHIELD FAZ POR VOCE -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px 20px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:12px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#fbbf24; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 5. O QUE O MEC SHIELD FAZ POR VOC&Ecirc; ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:14px 16px;">
                    $beneficiosHtml
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- RODAPE CORPORATIVO -->
          <tr>
            <td bgcolor="#0a0e17" style="background-color:#0a0e17; padding:18px 28px; border-top:1px solid #1f2937; text-align:center;">
              <p style="margin:0; font-size:12.5px; color:#94a3b8; font-weight:600;">
                MEC Shield Enterprise v$($script:EngineVersion) &bull; FIBS Prote&ccedil;&atilde;o 24/7 &bull; Desenvolvido por Rodrigo
              </p>
              <p style="margin:5px 0 0 0; font-size:11.5px; color:#64748b;">
                Powered by MEC Tecnologias Corporativas &bull; Central de Monitoramento Cont&iacute;nuo
              </p>
            </td>
          </tr>
        </table>
      </td>
    </tr>
  </table>
</body>
</html>
"@

        $mail = New-Object System.Net.Mail.MailMessage
        $mail.From = New-Object System.Net.Mail.MailAddress($sender, "MEC Shield - Nova Instalacao", [System.Text.Encoding]::UTF8)
        # Aceita varios destinatarios separados por ; ou , (antes, um unico valor com
        # separador lancava excecao e derrubava a notificacao inteira).
        foreach ($dest in ($recipient -split '[;,]')) {
            $d = $dest.Trim()
            if (-not [string]::IsNullOrWhiteSpace($d)) {
                try { $mail.To.Add($d) } catch { Log-Message "Aviso: destinatario invalido ignorado: '$d'" }
            }
        }
        if ($mail.To.Count -eq 0) { Log-Message "ERRO: nenhum destinatario valido em '$recipient'. E-mail nao enviado."; return }
        $mail.Subject = "[MEC Shield] Nova instalacao: protecao ativada - $clientName ($hostName)"
        $mail.SubjectEncoding = [System.Text.Encoding]::UTF8
        $mail.BodyEncoding = [System.Text.Encoding]::UTF8
        $mail.HeadersEncoding = [System.Text.Encoding]::UTF8

        $ct = New-Object System.Net.Mime.ContentType("text/html; charset=utf-8")
        $altView = [System.Net.Mail.AlternateView]::CreateAlternateViewFromString($htmlBody, [System.Text.Encoding]::UTF8, $ct.MediaType)
        $altView.ContentType = $ct

        $bannerPath = Get-BestBannerPath -preferredType "OK"
        if ($bannerPath -and (Test-Path $bannerPath)) {
            $res = New-Object System.Net.Mail.LinkedResource($bannerPath, "image/png")
            $res.ContentId = "mec_header"
            $altView.LinkedResources.Add($res)
        }
        $mail.AlternateViews.Add($altView)
        Add-MecMailDeliverability -Mail $mail -Sender $sender -HtmlBody $htmlBody

        Send-MailWithRetry -Mail $mail -SmtpServer $smtpServer -Port $port -UseSsl $useSsl -Pref $pref -Essential
        try { $mail.Dispose() } catch {}

        if ($global:mailSent) {
            Log-Message "E-mail de Boas-Vindas enviado com sucesso para: $recipient"
        } else {
            Log-Message "ATENCAO: o e-mail de Boas-Vindas NAO pode ser entregue. O cooldown nao sera armado, para que a proxima rotina tente avisar novamente."
        }
    } catch {
        Log-Message "Aviso: Falha ao enviar e-mail de Boas-Vindas: $_"
    }
}

# Traduz a mensagem tecnica de falha de rede/destino em um resumo claro e humano
# para quem recebe o e-mail (sem precisar entender termos como UNC, SYSTEM ou sessao).
function Format-NetworkFailureForEmail {
    param(
        [string]$RawReason,
        [string]$RawDestination,
        [string]$UncHost,
        [string]$TerminalName,
        [bool]$IsLocalServerDest
    )
    $alvoLabel = if (-not [string]::IsNullOrWhiteSpace($TerminalName)) { ConvertTo-HtmlSafe $TerminalName } elseif (-not [string]::IsNullOrWhiteSpace($UncHost)) { $UncHost } else { "computador de destino" }
    $pcRede = if (-not [string]::IsNullOrWhiteSpace($UncHost)) { " (<code>\\$UncHost</code>)" } else { "" }
    $destSafe = ConvertTo-HtmlSafe $RawDestination

    $resumoCausa = ""
    $acaoAgora = ""

    if ($IsLocalServerDest) {
        if ($RawReason -match "GBAK|Banco") {
            $resumoCausa = "O backup n&atilde;o p&ocirc;de ser gerado porque houve erro ao ler o banco de dados do Sismotel."
            $acaoAgora = "Acessar o servidor via AnyDesk/TeamViewer e verificar o servi&ccedil;o do Firebird e o log da tarefa."
        } elseif ($RawReason -match "Espaco|cheio|insuficiente|disk is full") {
            $resumoCausa = "O disco local onde fica a pasta <code>$destSafe</code> est&aacute; sem espa&ccedil;o livre suficiente."
            $acaoAgora = "Acessar o servidor e liberar espa&ccedil;o no disco onde os backups s&atilde;o salvos."
        } else {
            $resumoCausa = "A pasta local <code>$destSafe</code> no servidor n&atilde;o recebeu novos arquivos de backup."
            $acaoAgora = "Acessar o servidor, abrir o painel do MEC Shield e clicar em Executar Agora para testar a grava&ccedil;&atilde;o."
        }
    } else {
        if ($RawReason -match "Acesso negado|Access is denied|permissao|recusou a gravacao|bloqueou") {
            $resumoCausa = "O computador <strong>$alvoLabel</strong>$pcRede est&aacute; ligado na rede, mas a pasta compartilhada <code>$destSafe</code> bloqueou a grava&ccedil;&atilde;o (falta permiss&atilde;o de leitura/grava&ccedil;&atilde;o ou a senha de rede mudou)."
            $acaoAgora = "No computador <strong>$alvoLabel</strong>, liberar permiss&atilde;o de Grava&ccedil;&atilde;o/Modificar na pasta compartilhada ou atualizar a senha de rede no painel do MEC Shield."
        } elseif ($RawReason -match "Google Drive|Unidade mapeada|unidade do usuario|nao existe na sessao") {
            $resumoCausa = "A unidade externa ou Google Drive (<code>$destSafe</code>) est&aacute; desconectada ou fechada no servidor."
            $acaoAgora = "Acessar o servidor e confirmar se o aplicativo do Google Drive (ou HD externo) est&aacute; aberto e conectado."
        } elseif ($RawReason -match "Espaco|cheio|insuficiente|disk is full") {
            $resumoCausa = "O HD do computador externo <strong>$alvoLabel</strong>$pcRede est&aacute; cheio e n&atilde;o tem espa&ccedil;o para receber novos backups."
            $acaoAgora = "Liberar espa&ccedil;o no disco do computador <strong>$alvoLabel</strong>."
        } elseif ($RawReason -match "caminho da rede|inacessivel|nao abre nem para este usuario|nao respondeu ao ping|network path was not found|nao foi encontrado") {
            $resumoCausa = "O computador <strong>$alvoLabel</strong>$pcRede n&atilde;o foi encontrado na rede (pode estar desligado, com cabo de rede desconectado, com nome alterado ou a pasta deixou de ser compartilhada)."
            $acaoAgora = "Verificar se o computador <strong>$alvoLabel</strong> est&aacute; ligado na rede e se a pasta <code>$destSafe</code> abre normalmente no Windows Explorer do servidor."
        } elseif (-not [string]::IsNullOrWhiteSpace($RawReason)) {
            $resumoCausa = "N&atilde;o foi poss&iacute;vel acessar ou gravar na pasta externa <code>$destSafe</code> no computador <strong>$alvoLabel</strong>$pcRede."
            $acaoAgora = "Verificar se o computador <strong>$alvoLabel</strong> est&aacute; ligado e se a pasta <code>$destSafe</code> abre no Windows Explorer do servidor."
        } else {
            $resumoCausa = "A pasta externa <code>$destSafe</code> (<strong>$alvoLabel</strong>) n&atilde;o recebe novas c&oacute;pias de backup."
            $acaoAgora = "Verificar se o computador <strong>$alvoLabel</strong> est&aacute; ligado e conectado na rede."
        }
    }

    return (New-Object PSObject -Property @{
        ResumoCausa = $resumoCausa
        AcaoAgora   = $acaoAgora
        AlvoLabel   = $alvoLabel
    })
}

function Send-NetworkFailureAlert {
    param (
        [string]$Destination,
        [int]$DelayHours,
        [string]$TaskName,          # nome real da tarefa (ex.: BKP_EXTERNO) - usado no caminho do log
        [string]$TerminalName = "", # NetworkTerminalName configurado junto das credenciais
        [string]$FailureReason = ""
    )
    # Rotulo curto para assunto: prefere o nome do terminal, cai para o da tarefa
    $rotulo = if (-not [string]::IsNullOrWhiteSpace($TerminalName)) { $TerminalName } else { $TaskName }
    try {
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) {
            if (Test-Path $configFile) {
                try { $global:configData = Read-ConfigData -Path $configFile } catch {}
            }
        }
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) { return }

        $pref = $global:configData.Preferences
        $smtpServer = $pref.SmtpServer
        $recipient = $pref.RecipientEmail
        $sender = $pref.SenderEmail

        if ([string]::IsNullOrWhiteSpace($smtpServer) -or [string]::IsNullOrWhiteSpace($recipient) -or [string]::IsNullOrWhiteSpace($sender)) {
            return
        }

        $hostName = $env:COMPUTERNAME
        $port = if ($pref.SmtpPort -gt 0) { [int]$pref.SmtpPort } else { 587 }
        $useSsl = if ($null -ne $pref.SmtpUseSsl) { [bool]$pref.SmtpUseSsl } else { $false }
        $clientName = if (-not [string]::IsNullOrWhiteSpace($pref.ClientName)) { $pref.ClientName } else { "CLIENTE SISMOTEL" }
        $anyDeskId = if (-not [string]::IsNullOrWhiteSpace($pref.AnyDeskId)) { $pref.AnyDeskId } else { "N&atilde;o configurado" }
        $teamViewerId = if (-not [string]::IsNullOrWhiteSpace($pref.TeamViewerId)) { $pref.TeamViewerId } else { "N&atilde;o configurado" }
        $remoteBadges = Get-RemoteBadgesHtml -anyDeskId $anyDeskId -teamViewerId $teamViewerId
        $timestampNow = Get-Date -Format 'dd/MM/yyyy HH:mm:ss'

        $rawDestination = "$Destination".Trim()
        $rawFailureReason = "$FailureReason".Trim()
        $isLocalServerDest = (-not $rawDestination.StartsWith("\\")) -and (-not (Test-IsGoogleDrivePath -Path $rawDestination))
        $uncHost = if ($rawDestination -match '^\\\\([^\\\/]+)') { ConvertTo-HtmlSafe $matches[1] } else { "" }

        # Busca o ultimo backup local valido no servidor e o espaco livre para tranquilizar e informar quem le
        $ultimoLocalTxt = ""
        $espacoServidorTxt = ""
        try {
            $allLocalDests = @()
            if ($null -ne $global:configData.Tasks) {
                foreach ($tk in @($global:configData.Tasks)) {
                    if ($null -ne $tk.Destinations) {
                        foreach ($dItem in @($tk.Destinations)) {
                            if (-not [string]::IsNullOrWhiteSpace($dItem) -and -not "$dItem".Trim().StartsWith("\\")) {
                                $allLocalDests += "$dItem".Trim()
                            }
                        }
                    }
                }
            }
            $prefPrefix = if (-not [string]::IsNullOrWhiteSpace($pref.BackupFilePrefix)) { "$($pref.BackupFilePrefix)" } else { "BKP_SISMOTEL" }
            $ultimoLocalTxt = Get-LastGoodBackupText -Prefix $prefPrefix -Destinations $allLocalDests
        } catch {}
        try {
            $drvCheck = if ($allLocalDests.Count -gt 0) { [System.IO.Path]::GetPathRoot($allLocalDests[0]) } else { "C:\" }
            if (-not [string]::IsNullOrWhiteSpace($drvCheck)) {
                $dInf = New-Object System.IO.DriveInfo($drvCheck)
                if ($dInf.IsReady) {
                    $fGB = [Math]::Round($dInf.AvailableFreeSpace / 1GB, 1)
                    $tGB = [Math]::Round($dInf.TotalSize / 1GB, 1)
                    $espacoServidorTxt = "$drvCheck ($fGB GB livres de $tGB GB)"
                }
            }
        } catch {}
        $ultimoLocalHtml = ConvertTo-HtmlSafe $ultimoLocalTxt
        $espacoServidorHtml = ConvertTo-HtmlSafe $espacoServidorTxt

        $clientNameHtml = ConvertTo-HtmlSafe $clientName
        $TaskNameHtml = ConvertTo-HtmlSafe $TaskName
        $TerminalNameHtml = if ([string]::IsNullOrWhiteSpace($TerminalName)) { "(n&atilde;o informado)" } else { ConvertTo-HtmlSafe $TerminalName }
        $Destination = ConvertTo-HtmlSafe $Destination
        $FailureReason = ConvertTo-HtmlSafe $FailureReason

        $netInfo = Format-NetworkFailureForEmail -RawReason $rawFailureReason -RawDestination $rawDestination -UncHost $uncHost -TerminalName $TerminalName -IsLocalServerDest $isLocalServerDest

        $pingStepHtml = if (-not [string]::IsNullOrWhiteSpace($uncHost)) {
            "Confirmar se o computador <strong>$uncHost</strong> est&aacute; ligado na recep&ccedil;&atilde;o/escrit&oacute;rio e conectado na rede (voc&ecirc; pode testar abrindo o CMD no servidor e digitando <code>ping $uncHost</code>)."
        } else {
            "Confirmar no Windows Explorer do servidor se a unidade e a pasta <code>$Destination</code> est&atilde;o conectadas e abrindo normalmente."
        }
        $daysStr = if ($DelayHours -ge 24) { "$([Math]::Floor($DelayHours / 24)) dia(s) e $($DelayHours % 24)h" } else { "${DelayHours}h" }
        $urgencyColor = if ($DelayHours -ge 48) { "#b91c1c" } elseif ($DelayHours -ge 24) { "#dc2626" } else { "#d97706" }
        $urgencyLabel = if ($DelayHours -ge 48) {
            if ($isLocalServerDest) { "URGENTE - MAIS DE 2 DIAS SEM BACKUP LOCAL" } else { "ATEN&Ccedil;&Atilde;O - MAIS DE 2 DIAS SEM C&Oacute;PIA EXTERNA" }
        } elseif ($DelayHours -ge 24) {
            if ($isLocalServerDest) { "ATEN&Ccedil;&Atilde;O - 24H SEM BACKUP LOCAL" } else { "ATEN&Ccedil;&Atilde;O - 24H SEM C&Oacute;PIA EXTERNA" }
        } else {
            "AVISO PREVENTIVO"
        }
        $bannerSubtitle = if ($isLocalServerDest) { "PASTA LOCAL SEM NOVO BACKUP" } else { "COMPUTADOR EXTERNO INACESS&Iacute;VEL NA REDE" }

        # Resumo de 3 perguntas no topo (claro e direto para qualquer pessoa entender em 5 segundos)
        $topoAconteceu = if ($isLocalServerDest) {
            "A pasta local <code>$Destination</code> no servidor <strong>$hostName</strong> est&aacute; sem receber novos backups h&aacute; <strong>$daysStr</strong>. $($netInfo.ResumoCausa)"
        } else {
            "Faz <strong>$daysStr</strong> que o servidor n&atilde;o consegue enviar a c&oacute;pia extra do backup para a pasta <code>$Destination</code>. $($netInfo.ResumoCausa)"
        }

        $topoSeguroCor = if ($isLocalServerDest -or ($rawFailureReason -match "GBAK|Banco")) { "#fecaca" } else { "#a7f3d0" }
        $topoSeguro = if ($rawFailureReason -match "GBAK|Banco") {
            "<strong>ATEN&Ccedil;&Atilde;O:</strong> O banco de dados do Sismotel apresentou erro durante a leitura do backup e precisa ser verificado pela equipe t&eacute;cnica."
        } elseif ($isLocalServerDest) {
            "<strong>ATEN&Ccedil;&Atilde;O:</strong> Esta pasta local do servidor n&atilde;o est&aacute; recebendo arquivos novos h&aacute; $daysStr." + $(if ($ultimoLocalHtml) { " &Uacute;ltimo backup salvo no servidor: <strong>$ultimoLocalHtml</strong>." } else { "" })
        } else {
            "<strong>SIM, NO SERVIDOR PRINCIPAL EST&Aacute; 100% SEGURO.</strong> Os backups principais continuam sendo salvos normalmente dentro do servidor <strong>$hostName</strong>" + $(if ($ultimoLocalHtml) { " (&uacute;ltimo backup salvo: <strong>$ultimoLocalHtml</strong>)" } else { "" }) + ". O problema &eacute; <strong>somente na c&oacute;pia extra</strong> para o outro computador."
        }

        $topoFazer = $netInfo.AcaoAgora

        $htmlBody = @"
<!DOCTYPE html>
<html lang="pt-BR">
<head>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>MEC Shield - Alerta de Backup</title>
</head>
<body bgcolor="#090d16" style="margin:0; padding:0; background-color:#090d16; font-family:'Segoe UI', -apple-system, BlinkMacSystemFont, Roboto, Helvetica, Arial, sans-serif; color:#f8fafc;">
  <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#090d16" style="background-color:#090d16; padding:25px 10px;">
    <tr>
      <td align="center">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#111827" style="max-width:660px; background-color:#111827; border-radius:12px; overflow:hidden; border:1px solid #1e293b; box-shadow:0 20px 25px -5px rgba(0, 0, 0, 0.7);">

          <!-- BANNER OFICIAL MEC -->
          <tr>
            <td align="center" bgcolor="#0f172a" style="background-color:#0f172a; padding:0; margin:0; line-height:0;">
              <img src="cid:mec_header" alt="MEC Shield Enterprise" width="660" style="display:block; width:100%; max-width:660px; height:auto; border:0;" />
            </td>
          </tr>

          <!-- FAIXA DE STATUS PRINCIPAL -->
          <tr>
            <td bgcolor="$urgencyColor" style="background-color:$urgencyColor; color:#ffffff; padding:13px 28px; font-weight:800; font-size:14.5px; letter-spacing:0.5px; text-transform:uppercase;">
              &#9679; $urgencyLabel &bull; $bannerSubtitle
            </td>
          </tr>

          <!-- QUADRO RESUMO NO TOPO (3 RESPOSTAS CLARAS E DIRETAS) -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:18px 28px 8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#0f172a" style="background-color:#0f172a; border:1px solid #334155; border-left:6px solid $urgencyColor; border-radius:8px;">
                <tr><td style="padding:14px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE ACONTECEU</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:#ffffff; font-size:15.5px; line-height:1.55;">$topoAconteceu</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O BACKUP DO MOTEL EST&Aacute; SEGURO?</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:$topoSeguroCor; font-size:15.5px; line-height:1.55;">$topoSeguro</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE FAZER AGORA</td></tr>
                <tr><td style="padding:0 18px 14px 18px; color:#ffffff; font-size:15.5px; line-height:1.55;">$topoFazer</td></tr>
              </table>
            </td>
          </tr>

          <!-- v2.2.79: MAPA VISUAL (servidor OK -> computador externo sem resposta) -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:4px 28px 8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" style="border:1px solid #334155; border-radius:8px; background-color:#0f172a;">
                <tr>
                  <td width="40%" align="center" valign="middle" style="padding:14px 8px;">
                    <div style="display:inline-block; background-color:#16a34a; color:#ffffff; border-radius:8px; padding:10px 14px; font-weight:800; font-size:13px;">&#10004; SERVIDOR</div>
                    <div style="margin-top:6px; font-size:12px; color:#94a3b8;">$hostName</div>
                    <div style="font-size:12px; color:#4ade80;">backup salvo normalmente</div>
                  </td>
                  <td width="20%" align="center" valign="middle" style="padding:14px 0; color:#f87171; font-size:26px; font-weight:800;">&#8212;&#10006;&#8212;&gt;</td>
                  <td width="40%" align="center" valign="middle" style="padding:14px 8px;">
                    <div style="display:inline-block; background-color:#dc2626; color:#ffffff; border-radius:8px; padding:10px 14px; font-weight:800; font-size:13px;">&#10006; $TerminalNameHtml</div>
                    <div style="margin-top:6px; font-size:12px; color:#94a3b8;">computador da c&oacute;pia extra</div>
                    <div style="font-size:12px; color:#f87171;">n&atilde;o recebe a c&oacute;pia</div>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 1: DADOS DO CLIENTE, ACESSO REMOTO E DIAGNOSTICO -->
          <tr>
            <td bgcolor="#111827" style="padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border-radius:8px; border:1px solid #334155; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 1. DADOS DO CLIENTE E DIAGN&Oacute;STICO DO DESTINO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="padding:16px 18px;">
                    <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="font-size:14px; color:#ffffff;">
                      <tr>
                        <td width="38%" bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Cliente / Motel:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; font-weight:800; color:#ffffff; font-size:16px;">$clientNameHtml</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Servidor Principal:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; font-family:Consolas,monospace; font-weight:700; color:#38bdf8; font-size:14.5px;">$hostName</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">AnyDesk do Servidor:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0;">$($remoteBadges.AnyDesk)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">TeamViewer do Servidor:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0;">$($remoteBadges.TeamViewer)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Rotina / Tarefa:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; font-weight:700; color:#f1f5f9; font-size:14.5px;">$TaskNameHtml</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Computador de Destino:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; font-weight:700; color:#fbbf24; font-size:14.5px;">$TerminalNameHtml $(if ($uncHost) { "<span style='color:#94a3b8; font-family:Consolas,monospace; font-size:13px;'>(\\$uncHost)</span>" })</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Pasta que N&atilde;o Abre:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; font-family:Consolas,monospace; font-size:13px; color:#fca5a5; word-break:break-all;">$Destination</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Tempo sem C&oacute;pia Externa:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; font-weight:800; color:#ef4444; font-size:15.5px;">$daysStr</td>
                      </tr>
                      $(if ($ultimoLocalHtml) {
                      "<tr>
                        <td bgcolor='#1e293b' style='padding:6px 0; color:#94a3b8; font-weight:600;'>&Uacute;ltimo Backup no Servidor:</td>
                        <td bgcolor='#1e293b' style='padding:6px 0; color:#34d399; font-weight:700; font-size:13.5px;'>&#10004; $ultimoLocalHtml</td>
                      </tr>"
                      })
                      $(if ($espacoServidorHtml) {
                      "<tr>
                        <td bgcolor='#1e293b' style='padding:6px 0; color:#94a3b8; font-weight:600;'>Espa&ccedil;o Livre no Servidor:</td>
                        <td bgcolor='#1e293b' style='padding:6px 0; font-family:Consolas,monospace; color:#cbd5e1; font-size:13.5px;'>$espacoServidorHtml</td>
                      </tr>"
                      })
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;" valign="top">Motivo Identificado:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#fde68a; font-size:13.5px; line-height:1.5;">$($netInfo.ResumoCausa)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#94a3b8; font-weight:600;">Data deste Aviso:</td>
                        <td bgcolor="#1e293b" style="padding:6px 0; color:#cbd5e1; font-size:13.5px;">$timestampNow</td>
                      </tr>
                    </table>
                    $(if ($FailureReason) {
                    "<div style='margin-top:12px; padding:10px 12px; background-color:#0f172a; border:1px solid #334155; border-radius:6px;'>
                      <div style='color:#94a3b8; font-size:11px; font-weight:700; text-transform:uppercase; letter-spacing:0.5px; margin-bottom:4px;'>Detalhe t&eacute;cnico do teste (para o suporte):</div>
                      <div style='color:#cbd5e1; font-family:Consolas,monospace; font-size:12px; line-height:1.5; word-break:break-word;'>$FailureReason</div>
                    </div>"
                    })
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 2: COMO RESOLVER PASSO A PASSO -->
          <tr>
            <td bgcolor="#111827" style="padding:8px 28px 20px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border-radius:8px; border:1px solid #334155; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#fbbf24; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 2. COMO RESOLVER PASSO A PASSO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="padding:16px 18px; font-size:13.5px; color:#e2e8f0; line-height:1.75;">
                    $(if ($isLocalServerDest) {
                    @"
                    <div style="margin-bottom:10px;">
                      <strong style="color:#fbbf24;">1. Acessar o Servidor:</strong> Conecte no servidor <strong>$hostName</strong> (AnyDesk <strong>$anyDeskId</strong> ou TeamViewer <strong>$teamViewerId</strong>).
                    </div>
                    <div style="margin-bottom:10px;">
                      <strong style="color:#fbbf24;">2. Verificar a Pasta e o Espa&ccedil;o em Disco:</strong> Confira se a pasta <code>$Destination</code> existe e se o disco tem espa&ccedil;o livre.
                    </div>
                    <div>
                      <strong style="color:#fbbf24;">3. Testar pelo Painel:</strong> Abra o <strong>MEC Shield</strong> na &aacute;rea de trabalho e clique em <em>Executar Agora</em> para acompanhar o backup.
                    </div>
"@
                    } else {
                    @"
                    <div style="margin-bottom:10px;">
                      <strong style="color:#fbbf24;">1. Verificar se o outro computador est&aacute; ligado:</strong> $pingStepHtml
                    </div>
                    <div style="margin-bottom:10px;">
                      <strong style="color:#fbbf24;">2. Testar se a pasta abre no Servidor:</strong> No servidor <strong>$hostName</strong>, aperte as teclas <code>Windows + R</code>, digite <code>$Destination</code> e d&ecirc; Enter:
                      <div style="margin-top:4px; margin-left:14px; color:#cbd5e1; font-size:13px;">
                        &bull; <strong>Se der erro dizendo que n&atilde;o foi encontrado:</strong> O outro computador est&aacute; desligado, com cabo de rede solto, trocou de nome ou a pasta parou de ser compartilhada (ex.: ap&oacute;s formata&ccedil;&atilde;o).<br/>
                        &bull; <strong>Se pedir usu&aacute;rio e senha ou der Acesso Negado:</strong> No outro computador, clique com o bot&atilde;o direito na pasta de backup &rarr; <em>Propriedades</em> &rarr; <em>Compartilhamento</em> e libere permiss&atilde;o de grava&ccedil;&atilde;o/altera&ccedil;&atilde;o.
                      </div>
                    </div>
                    <div style="margin-bottom:10px;">
                      <strong style="color:#fbbf24;">3. Confirmar no Painel do MEC Shield:</strong> Abra o <strong>MEC Shield</strong> no servidor, clique em <em>Editar Tarefa</em> (<strong>$TaskNameHtml</strong>) e use o bot&atilde;o <em>Testar Conex&atilde;o</em>.
                    </div>
                    <div style="padding:10px 12px; background-color:#052e16; border:1px solid #065f46; border-radius:6px; color:#d1fae5; font-size:13px;">
                      &#10004; <strong>Fique tranquilo quanto ao banco de dados:</strong> Enquanto voc&ecirc; ajusta a conex&atilde;o com esse computador externo, o <strong>Sismotel</strong> e os backups locais dentro do servidor principal continuam funcionando normalmente.
                    </div>
"@
                    })
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- RODAPE CORPORATIVO -->
          <tr>
            <td bgcolor="#0a0e17" style="background-color:#0a0e17; padding:18px 28px; border-top:1px solid #1f2937; text-align:center;">
              <p style="margin:0; font-size:12.5px; color:#94a3b8; font-weight:600;">
                MEC Shield Enterprise v$($script:EngineVersion) &bull; FIBS Prote&ccedil;&atilde;o 24/7 &bull; Desenvolvido por Rodrigo
              </p>
              <p style="margin:5px 0 0 0; font-size:11.5px; color:#64748b;">
                Powered by MEC Tecnologias Corporativas &bull; Central de Monitoramento Cont&iacute;nuo
              </p>
            </td>
          </tr>

        </table>
      </td>
    </tr>
  </table>
</body>
</html>
"@

        $mail = New-Object System.Net.Mail.MailMessage
        $mail.From = New-Object System.Net.Mail.MailAddress($sender, "MEC Shield - Alerta de Backup Externo", [System.Text.Encoding]::UTF8)
        # Aceita varios destinatarios separados por ; ou , (antes, um unico valor com
        # separador lancava excecao e derrubava a notificacao inteira).
        foreach ($dest in ($recipient -split '[;,]')) {
            $d = $dest.Trim()
            if (-not [string]::IsNullOrWhiteSpace($d)) {
                try { $mail.To.Add($d) } catch { Log-Message "Aviso: destinatario invalido ignorado: '$d'" }
            }
        }
        if ($mail.To.Count -eq 0) { Log-Message "ERRO: nenhum destinatario valido em '$recipient'. E-mail nao enviado."; return }
        $identificacao = if ($rotulo -ne $TaskName -and -not [string]::IsNullOrWhiteSpace($TerminalName)) {
            "$rotulo / $TaskName"
        } else { $TaskName }
        $mail.Subject = "[MEC Shield] Alerta: $identificacao sem backup ha ${daysStr} - $clientName ($hostName)"
        $mail.SubjectEncoding = [System.Text.Encoding]::UTF8
        $mail.BodyEncoding = [System.Text.Encoding]::UTF8
        $mail.HeadersEncoding = [System.Text.Encoding]::UTF8

        $ct = New-Object System.Net.Mime.ContentType("text/html; charset=utf-8")
        $altView = [System.Net.Mail.AlternateView]::CreateAlternateViewFromString($htmlBody, [System.Text.Encoding]::UTF8, $ct.MediaType)
        $altView.ContentType = $ct

        $bannerPath = Get-BestBannerPath -preferredType "WARNING"
        if ($bannerPath -and (Test-Path $bannerPath)) {
            $res = New-Object System.Net.Mail.LinkedResource($bannerPath, "image/png")
            $res.ContentId = "mec_header"
            $altView.LinkedResources.Add($res)
        }
        $mail.AlternateViews.Add($altView)

        $txtNet = @()
        $txtNet += "MEC Shield - Alerta: $identificacao sem backup ha $daysStr"
        $txtNet += ""
        $txtNet += "O QUE ACONTECEU"
        $txtNet += (ConvertTo-MailPlainText -Html $topoAconteceu)
        $txtNet += ""
        $txtNet += "O BACKUP DO MOTEL ESTA SEGURO?"
        $txtNet += (ConvertTo-MailPlainText -Html $topoSeguro)
        $txtNet += ""
        $txtNet += "O QUE FAZER AGORA"
        $txtNet += (ConvertTo-MailPlainText -Html $topoFazer)
        $txtNet += ""
        $txtNet += "Cliente: $clientName | Servidor: $hostName | Tarefa: $TaskName | Destino: $rawDestination"
        $txtNet += "AnyDesk: $(ConvertTo-MailPlainText -Html $anyDeskId) | TeamViewer: $(ConvertTo-MailPlainText -Html $teamViewerId)"
        if (-not [string]::IsNullOrWhiteSpace($rawFailureReason)) {
            $txtNet += ""
            $txtNet += "DETALHE TECNICO:"
            $txtNet += $rawFailureReason
        }
        Add-MecMailDeliverability -Mail $mail -Sender $sender -HtmlBody $htmlBody -PlainText ($txtNet -join "`r`n")

        Send-MailWithRetry -Mail $mail -SmtpServer $smtpServer -Port $port -UseSsl $useSsl -Pref $pref
        try { $mail.Dispose() } catch {}

        if ($global:mailSent) {
            Log-Message "E-mail de ALERTA DE BACKUP EXTERNO enviado com sucesso para: $recipient"
        } else {
            Log-Message "ATENCAO: o e-mail de ALERTA DE BACKUP EXTERNO NAO pode ser entregue. O cooldown nao sera armado, para que a proxima rotina tente avisar novamente."
        }
    } catch {
        Log-Message "Aviso: Falha ao enviar e-mail de alerta de backup externo: $_"
    }
}

# ==============================================================================
# MONITOR DE SAUDE DE DESTINOS EXTERNOS E REDE (24 HORAS CONTINUO)
# ==============================================================================
# Grava no network_tracker.json apenas as entradas que este processo atualizou,
# relendo o arquivo sob trava: monitor horario e rotina de backup nao apagam mais
# as atualizacoes um do outro.
function Save-NetworkTrackerEntries {
    param([hashtable]$Entries, [string[]]$Keys)
    $trackerFile = Join-Path $scriptDir "network_tracker.json"
    try {
        Invoke-WithMecLock -Name "State" -Script {
            $current = @{}
            if (Test-Path $trackerFile) {
                try { $current = ConvertTo-HashtableCompat (Read-JsonStateSafe -Path $trackerFile) } catch {}
            }
            foreach ($k in ($Keys | Select-Object -Unique)) {
                if ($Entries.ContainsKey($k)) { $current[$k] = $Entries[$k] }
            }
            Save-JsonState -Path $trackerFile -Data $current
        }
    } catch {
        Log-Message "Aviso ao gravar o rastreador de destinos: $_"
    }
}

function Test-ExternalDestinationsHealth {
    param (
        [string]$TaskName = "BKP_EXTERNO",
        [string[]]$Destinations = @(),
        [string]$FailureReason = "",
        # Derrubar conexoes antigas com o host (erro 1219) so e seguro quando nenhum
        # backup esta copiando para ele. O modo monitor so passa este switch se
        # conseguir a trava de backup.
        [switch]$AllowDisconnect
    )
    try {
        if ($null -eq $global:configData -or $null -eq $global:configData.Tasks) {
            if (Test-Path $configFile) {
                try { $global:configData = Read-ConfigData -Path $configFile } catch {}
            }
        }
        if ($null -eq $global:configData -or $null -eq $global:configData.Tasks) { return }

        $tConf = @($global:configData.Tasks | Where-Object { $_.TaskName -eq $TaskName }) | Select-Object -First 1
        if ($null -eq $tConf) {
            $tConf = @($global:configData.Tasks | Where-Object { $_.TaskName -match "EXTERN" }) | Select-Object -First 1
        }
        if ($null -eq $tConf) { return }
        if ($null -ne $tConf.AlertOnMissingBackup -and [bool]$tConf.AlertOnMissingBackup -eq $false) { return }

        $destsToCheck = @()
        if ($null -ne $Destinations -and @($Destinations).Count -gt 0) {
            $destsToCheck = @($Destinations)
        } elseif ($null -ne $tConf.Destinations) {
            $destsToCheck = @($tConf.Destinations)
        }

        if ($destsToCheck.Count -eq 0) { return }

        # Prazo configuravel (Preferences.ExternalAlertHours). Padrao 24h.
        $alertHours = 24
        if ($null -ne $global:configData.Preferences -and $null -ne $global:configData.Preferences.ExternalAlertHours) {
            $cand = 0
            if ([int]::TryParse("$($global:configData.Preferences.ExternalAlertHours)", [ref]$cand) -and $cand -ge 1) {
                $alertHours = $cand
            }
        }

        $networkTrackerFile = Join-Path $scriptDir "network_tracker.json"
        $netTracker = @{}
        if (Test-Path $networkTrackerFile) {
            try { $netTracker = ConvertTo-HashtableCompat (Read-JsonStateSafe -Path $networkTrackerFile) }
    catch { Log-Message "Aviso: falha ao ler o rastreador de destinos: $_" }
        }

        $netTerm = if (-not [string]::IsNullOrWhiteSpace($tConf.NetworkTerminalName)) { $tConf.NetworkTerminalName } else { "" }
        $nomeTarefaReal = if (-not [string]::IsNullOrWhiteSpace($tConf.TaskName)) { $tConf.TaskName } else { $TaskName }

        $touchedKeys = @()
        foreach ($dest in $destsToCheck) {
            $destTrim = $dest.TrimEnd('\', '/')
            if ([string]::IsNullOrWhiteSpace($destTrim)) { continue }
            if (Test-IsSystemReservedDrive -Path $destTrim) { continue }

            # Traducao automatica de unidade mapeada (ex: Z:\... -> \\servidor\pasta\...) para servicos Windows (SYSTEM)
            $destResolved = Resolve-MappedDrivePath $destTrim
            if ($destResolved -ne $destTrim) {
                $destTrim = $destResolved.TrimEnd('\', '/')
            }
            $destGd = Resolve-GoogleDriveDestinationPath -Path $destTrim -DefaultFolder $nomeTarefaReal
            if ($destGd -ne $destTrim) {
                $destTrim = $destGd.TrimEnd('\', '/')
            }

            if (-not $netTracker.ContainsKey($destTrim)) { $netTracker[$destTrim] = @{} }
            $touchedKeys += $destTrim
            $detectedReason = $FailureReason

            $authFailureReason = ""

            # Checagem Fisica Real de Arquivos .GZ no destino
            $realLastBackupTime = $null
            $destAccessible = $false
            # Mesma ordem do backup: conta do servidor e, se ela nao enxergar a pasta de
            # rede, o usuario e senha de rede (senao o monitor alertaria um destino que grava).
            $credMonitor = $null
            if ($destTrim.StartsWith("\\") -and (Test-IsSystemAccount)) {
                $credMonitor = Get-NetworkCredentialForDestination -Destination $destTrim -Tasks $global:configData.Tasks
            }
            foreach ($comSenha in @($false, $true)) {
                if ($destAccessible -or ($comSenha -and $null -eq $credMonitor)) { break }
                $sessaoMonitor = $null
                try {
                    if ($comSenha) {
                        $sessaoMonitor = Enter-NetworkCredential -UNCPath $destTrim -User $credMonitor.User -Password $credMonitor.Password
                        if (-not $sessaoMonitor.Ok) { $authFailureReason = "Login de rede como '$($credMonitor.User)' nao abriu: $($sessaoMonitor.Error)"; break }
                    }
                    if (Test-Path $destTrim) {
                        $destAccessible = $true
                        $pfxMon = if (-not [string]::IsNullOrWhiteSpace($tConf.BackupFilePrefix)) { "$($tConf.BackupFilePrefix)".Trim() } elseif ($nomeTarefaReal -like "*EXTERNO*") { "BKP_EXTERNO" } else { "BKP_SISMOTEL" }
                        $existingGzs = @(Get-PrefixBackupFiles -Directory $destTrim -Prefix $pfxMon | Where-Object { $_.Length -gt 0 })
                        if ($existingGzs.Count -eq 0) {
                            $existingGzs = @(Get-ChildItem -Path "$destTrim\*" -Include "*.GZ", "*.zip" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer -and $_.Length -gt 0 -and ($pfxMon -ne "BKP_EXTERNO" -or $_.Name -notmatch '^BKP_SISMOTEL[-_]') } | Sort-Object LastWriteTime -Descending)
                        }
                        if ($existingGzs.Count -gt 0) {
                            $realLastBackupTime = $existingGzs[0].LastWriteTime
                        }
                    } elseif ($comSenha) {
                        $authFailureReason = "A pasta nao abriu nem com o usuario de rede '$($sessaoMonitor.Account)' (senha errada, usuario sem permissao ou terminal desligado)."
                    }
                } catch {
                } finally {
                    Exit-NetworkCredential $sessaoMonitor
                }
            }

            $hoursSince = 0
            if ($destAccessible) {
                if ($null -ne $realLastBackupTime) {
                    $hoursSince = ((Get-Date) - $realLastBackupTime).TotalHours
                    # Atualiza o timestamp com base no arquivo real encontrado no disco
                    $netTracker[$destTrim].LastSuccess = $realLastBackupTime.ToString("o")
                    if ($hoursSince -lt $alertHours) {
                        $netTracker[$destTrim].FirstFailure = $null
                        $netTracker[$destTrim].LastAlert = $null
                        $netTracker[$destTrim].LastFailureReason = $null
                    } else {
                        if (-not $netTracker[$destTrim].FirstFailure) {
                            $netTracker[$destTrim].FirstFailure = $realLastBackupTime.ToString("o")
                        }
                        if ([string]::IsNullOrWhiteSpace($detectedReason)) {
                            $detectedReason = "Arquivos de backup na pasta de destino estao desatualizados ha mais de $alertHours horas."
                        }
                    }
                } else {
                    # Pasta acessivel mas 0 arquivos .GZ encontrados (pasta limpa, formatada ou recem criada)
                    if (-not $netTracker[$destTrim].FirstFailure) {
                        $netTracker[$destTrim].FirstFailure = if ($netTracker[$destTrim].LastSuccess) { $netTracker[$destTrim].LastSuccess } else { (Get-Date).ToString("o") }
                    }
                    $firstFail = [DateTime]::Parse($netTracker[$destTrim].FirstFailure)
                    $hoursSince = ((Get-Date) - $firstFail).TotalHours
                    if ([string]::IsNullOrWhiteSpace($detectedReason)) {
                        $detectedReason = "Nenhum arquivo de backup encontrado no destino (pasta vazia, formatada ou recem-criada)."
                    }
                }
            } else {
                # Destino inacessivel (desligado, descompartilhado, rede fora ou credenciais recusadas)
                if (-not [string]::IsNullOrWhiteSpace($FailureReason)) {
                    $netTracker[$destTrim].LastFailureReason = $FailureReason
                }
                if (-not $netTracker[$destTrim].FirstFailure) {
                    $netTracker[$destTrim].FirstFailure = if ($netTracker[$destTrim].LastSuccess) { $netTracker[$destTrim].LastSuccess } else { (Get-Date).ToString("o") }
                }
                $firstFail = [DateTime]::Parse($netTracker[$destTrim].FirstFailure)
                $hoursSince = ((Get-Date) - $firstFail).TotalHours
                if ([string]::IsNullOrWhiteSpace($detectedReason)) {
                    $raizDestino = [System.IO.Path]::GetPathRoot($destTrim)
                    $detectedReason = if (-not [string]::IsNullOrWhiteSpace("$($netTracker[$destTrim].LastFailureReason)")) {
                        "$($netTracker[$destTrim].LastFailureReason)"
                    } elseif (-not [string]::IsNullOrWhiteSpace($authFailureReason)) {
                        $authFailureReason
                    } elseif (-not $destTrim.StartsWith("\\") -and -not [string]::IsNullOrWhiteSpace($raizDestino) -and -not (Test-Path $raizDestino)) {
                        "A unidade $raizDestino so existe com um usuario logado (Google Drive, OneDrive ou unidade do usuario): ninguem logado no servidor, aplicativo de sincronizacao fechado ou a copia pela sessao do usuario falhou."
                    } else {
                        "Terminal offline, pasta descompartilhada, ou pasta sem permissao para o servico e ninguem logado no servidor."
                    }
                }
            }

            if ($hoursSince -ge $alertHours) {
                $lastAlert = if ($netTracker[$destTrim].LastAlert) { [DateTime]::Parse($netTracker[$destTrim].LastAlert) } else { [DateTime]::MinValue }
                if (((Get-Date) - $lastAlert).TotalHours -ge $alertHours) {
                    Log-Message "ALERTA CRITICO DISPARADO (prazo ${alertHours}h): Destino '$destTrim' sem backup valido ha $([Math]::Round($hoursSince, 1)) horas (limite ${alertHours}h). Motivo: $detectedReason"
                    $global:mailSent = $false
                    Send-NetworkFailureAlert -Destination $destTrim -DelayHours ([Math]::Round($hoursSince)) -TaskName $nomeTarefaReal -TerminalName $netTerm -FailureReason $detectedReason
                    if ($global:mailSent) {
                        $netTracker[$destTrim].LastAlert = (Get-Date).ToString("o")
                    } else {
                        # Envio falhou: nao silenciar este destino. A proxima passagem do
                        # monitor (dentro de 1 hora) tentara avisar de novo.
                        Log-Message "Alerta de '$destTrim' NAO foi entregue. Sera retentado na proxima verificacao do monitor."
                    }
                }
            }
        }

        Save-NetworkTrackerEntries -Entries $netTracker -Keys @($touchedKeys)
    } catch {
        Log-Message "Aviso em Test-ExternalDestinationsHealth: $_"
    }
}

# ==============================================================================
# MODULO DE AUDITORIA PREVENTIVA DE INTEGRIDADE & SAUDE DO BANCO EM SANDBOX
# ==============================================================================

function Get-OptimalSandboxDir {
    param (
        [string]$DbPath,
        [double]$DbSizeMB,
        [string[]]$ConfiguredDestinations
    )
    
    # A restauracao de teste tem ao mesmo tempo o FBK extraido e o FDB restaurado:
    # exige 2.5x o banco (minimo 4096 MB), mais a reserva de 5 GB do disco (no disco
    # do banco, 8 GB)
    # (antes 1.5x, e a auditoria das 03:30 podia zerar o disco do banco).
    $minRequiredMB = Get-RequiredFreeMB -DbSizeMB $DbSizeMB -Factor 2.5 -MinMB 4096
    $dbDrive = [System.IO.Path]::GetPathRoot($DbPath)
    
    $candidates = @()
    if ($null -ne $ConfiguredDestinations) {
        foreach ($dest in $ConfiguredDestinations) {
            if ([string]::IsNullOrWhiteSpace($dest)) { continue }
            if ($dest.StartsWith("\\")) { continue } # Nunca usar rede para sandbox temporario
            if (Test-IsGoogleDrivePath -Path $dest) { continue } # Nunca usar Google Drive para sandbox temporario
            $root = [System.IO.Path]::GetPathRoot($dest)
            if (Test-Path $root) { $candidates += $dest }
        }
    }
    
    $drives = @([System.IO.DriveInfo]::GetDrives() | Where-Object { $_.IsReady -and ($_.DriveType -eq 'Fixed' -or $_.DriveType -eq 'Removable') -and -not (Test-IsSystemReservedDrive -Path $_.Name) -and -not (Test-IsGoogleDrivePath -Path $_.Name) })
    
    # Prioridade 1: Disco INTERNO (Fixed) diferente do disco do banco (ex: D: quando banco esta em C:)
    foreach ($d in @($drives | Where-Object { $_.DriveType -eq 'Fixed' -and $_.Name -ne $dbDrive })) {
        $freeMB = [math]::Round($d.AvailableFreeSpace / 1MB, 0)
        if ($freeMB -ge $minRequiredMB) {
            foreach ($c in $candidates) {
                if ([System.IO.Path]::GetPathRoot($c) -eq $d.Name) {
                    $sandboxPath = Join-Path $c "_temp_audit"
                    if (Test-WritableDirectory -Path $sandboxPath) {
                        return (New-Object PSObject -Property @{ Path = $sandboxPath; Drive = $d.Name; FreeMB = $freeMB; RequiredMB = $minRequiredMB; Status = "OK" })
                    }
                }
            }
            $sandboxPath = Join-Path $d.Name "BKP_SISMOTEL\_temp_audit"
            if (Test-WritableDirectory -Path $sandboxPath) {
                return (New-Object PSObject -Property @{ Path = $sandboxPath; Drive = $d.Name; FreeMB = $freeMB; RequiredMB = $minRequiredMB; Status = "OK" })
            }
        }
    }
    
    # Prioridade 2: O mesmo disco do banco (ex: C: quando so existe C:, ou D: quando C: esta cheio),
    # DESDE QUE tenha espaco com folga. Nunca grava no $scriptDir se ele estiver em OUTRA unidade!
    $sameDrive = $drives | Where-Object { $_.Name -eq $dbDrive } | Select-Object -First 1
    if ($null -ne $sameDrive) {
        $freeMB = [math]::Round($sameDrive.AvailableFreeSpace / 1MB, 0)
        $reqDbDrive = Get-RequiredFreeMB -DbSizeMB $DbSizeMB -Factor 2.5 -MinMB 4096 -DriveTotalMB ($sameDrive.TotalSize / 1MB) -IsDbDrive $true
        if ($freeMB -ge $reqDbDrive) {
            foreach ($c in $candidates) {
                if ([System.IO.Path]::GetPathRoot($c) -ieq $sameDrive.Name) {
                    $sandboxPath = Join-Path $c "_temp_audit"
                    if (Test-WritableDirectory -Path $sandboxPath) {
                        return (New-Object PSObject -Property @{ Path = $sandboxPath; Drive = $sameDrive.Name; FreeMB = $freeMB; RequiredMB = $reqDbDrive; Status = "OK" })
                    }
                }
            }
            $scriptRootAud = [System.IO.Path]::GetPathRoot($scriptDir)
            $sandboxPath = if ($scriptRootAud -ieq $sameDrive.Name) { Join-Path $scriptDir "_temp_audit" } else { Join-Path $sameDrive.Name "BKP_SISMOTEL\_temp_audit" }
            if (Test-WritableDirectory -Path $sandboxPath) {
                return (New-Object PSObject -Property @{ Path = $sandboxPath; Drive = $sameDrive.Name; FreeMB = $freeMB; RequiredMB = $reqDbDrive; Status = "OK" })
            }
        }
    }
    
    # Prioridade 3: Disco removivel (HD externo USB E:) como ultimo recurso
    foreach ($d in @($drives | Where-Object { $_.DriveType -eq 'Removable' })) {
        $freeMB = [math]::Round($d.AvailableFreeSpace / 1MB, 0)
        if ($freeMB -ge $minRequiredMB) {
            $sandboxPath = Join-Path $d.Name "BKP_SISMOTEL\_temp_audit"
            if (Test-WritableDirectory -Path $sandboxPath) {
                return (New-Object PSObject -Property @{ Path = $sandboxPath; Drive = $d.Name; FreeMB = $freeMB; RequiredMB = $minRequiredMB; Status = "OK" })
            }
        }
    }
    
    # Nenhum disco possui espaco suficiente
    return (New-Object PSObject -Property @{ Path = $null; Drive = $null; FreeMB = 0; RequiredMB = $minRequiredMB; Status = "INSUFFICIENT_SPACE" })
}

# Estado da auditoria diaria em arquivo proprio (audit_state.json). Antes a data
# era gravada reescrevendo o config.json inteiro, concorrendo com a interface.
function Get-AuditState {
    $f = Join-Path $scriptDir "audit_state.json"
    $st = (New-Object PSObject -Property @{ LastAuditDate = ""; LastResult = ""; ConsecutiveInconclusive = 0; LastInconclusiveAlert = $null; ConsecutiveNotRestorable = 0; LastNotRestorableAlert = $null; LastIndexWarning = ""; LastIndexWarningDate = ""; LastTransactionGap = 0 })
    try {
        if (Test-Path $f) {
            $raw = Read-JsonStateSafe -Path $f; if ($null -eq $raw) { $raw = New-Object PSObject }
            foreach ($p in @($st.PSObject.Properties)) {
                $prop = $p.Name
                if ($null -ne $raw.PSObject.Properties[$prop]) { $st.PSObject.Properties[$prop].Value = $raw.PSObject.Properties[$prop].Value }
            }
        } elseif ($null -ne $global:configData -and $null -ne $global:configData.Preferences -and -not [string]::IsNullOrWhiteSpace($global:configData.Preferences.LastAuditDate)) {
            # Migracao: instalacoes antigas guardavam a data no config.json
            $st.LastAuditDate = "$($global:configData.Preferences.LastAuditDate)"
        }
    } catch {}
    if ($null -eq $st.ConsecutiveInconclusive) { $st.ConsecutiveInconclusive = 0 }
    if ($null -eq $st.ConsecutiveNotRestorable) { $st.ConsecutiveNotRestorable = 0 }
    return $st
}

function Save-AuditState {
    param($State)
    $f = Join-Path $scriptDir "audit_state.json"
    try {
        Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $f -Data $State }
    } catch {
        Log-Message "Aviso ao gravar o estado da auditoria: $_"
    }
}

function Send-AuditAlertNotification {
    param (
        [string]$ClientName,
        [string]$AnyDeskId,
        [string]$TeamViewerId,
        [string]$DbPath,
        [int]$RecordErrors,
        [int]$PageErrors,
        [long]$TransactionGap,
        [long]$NextTransaction,
        [string]$AuditLogSnippet,
        [string]$Headline = "ANOMALIA DETECTADA NO FIREBIRD",
        [string]$Diagnosis = "",
        # Cooldown interno: se LastAlertTimestamp estiver dentro de CooldownHours,
        # a funcao bloqueia o envio ela mesma, sem depender do chamador.
        # Deixe CooldownHours = 0 (padrao) para disparo imediato sem cooldown.
        [double]$CooldownHours = 0,
        [string]$LastAlertTimestamp = $null
    )
    # Guarda de cooldown: protege contra chamadas duplicadas (ex: -ForceAudit multiplo)
    if ($CooldownHours -gt 0 -and (Test-WithinCooldown -Timestamp $LastAlertTimestamp -Hours $CooldownHours)) {
        $h = [Math]::Round(((Get-Date) - [DateTime]::Parse("$LastAlertTimestamp")).TotalHours, 1)
        Log-Message "[AUDITORIA ZERO SPAM] Alerta '$Headline' suprimido: cooldown de ${CooldownHours}h ativo (ultimo envio ha ${h}h)."
        return
    }
    $headlineHtml = ConvertTo-HtmlSafe $Headline
    $diagnosisHtml = ConvertTo-HtmlSafe $Diagnosis
    $AuditLogSnippet = ConvertTo-HtmlSafe $AuditLogSnippet
    $DbPath = ConvertTo-HtmlSafe $DbPath
    try {
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) {
            if (Test-Path $configFile) {
                try { $global:configData = Read-ConfigData -Path $configFile } catch {}
            }
        }
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) { return }

        $pref = $global:configData.Preferences
        $smtpServer = $pref.SmtpServer
        $recipient = $pref.RecipientEmail
        $sender = $pref.SenderEmail

        if ([string]::IsNullOrWhiteSpace($smtpServer) -or [string]::IsNullOrWhiteSpace($recipient) -or [string]::IsNullOrWhiteSpace($sender)) {
            return
        }

        $hostName = $env:COMPUTERNAME
        $port = if ($pref.SmtpPort -gt 0) { [int]$pref.SmtpPort } else { 587 }
        $useSsl = if ($null -ne $pref.SmtpUseSsl) { [bool]$pref.SmtpUseSsl } else { $false }
        $cleanClient = if (-not [string]::IsNullOrWhiteSpace($ClientName)) { $ClientName } elseif (-not [string]::IsNullOrWhiteSpace($pref.ClientName)) { $pref.ClientName } else { "CLIENTE SISMOTEL" }
        $cleanAnyDesk = if (-not [string]::IsNullOrWhiteSpace($AnyDeskId)) { $AnyDeskId } elseif (-not [string]::IsNullOrWhiteSpace($pref.AnyDeskId)) { $pref.AnyDeskId } else { "N&atilde;o configurado" }
        $cleanTv = if (-not [string]::IsNullOrWhiteSpace($TeamViewerId)) { $TeamViewerId } elseif (-not [string]::IsNullOrWhiteSpace($pref.TeamViewerId)) { $pref.TeamViewerId } else { "N&atilde;o configurado" }
        $remoteBadges = Get-RemoteBadgesHtml -anyDeskId $cleanAnyDesk -teamViewerId $cleanTv
        $timestampNow = Get-Date -Format 'dd/MM/yyyy HH:mm:ss'

        # Valor negativo = gfix/gstat nao rodou: mostra "nao verificado", nunca um 0 verde
        $recordColor = if ($RecordErrors -gt 0) { "#ef4444" } elseif ($RecordErrors -lt 0) { "#94a3b8" } else { "#10b981" }
        $pageColor = if ($PageErrors -gt 0) { "#ef4444" } elseif ($PageErrors -lt 0) { "#94a3b8" } else { "#10b981" }
        $recordText = if ($RecordErrors -lt 0) { "n&atilde;o verificado" } else { "$RecordErrors" }
        $pageText = if ($PageErrors -lt 0) { "n&atilde;o verificado" } else { "$PageErrors" }
        $gapColor = "#94a3b8"
        $limitColor = if ($NextTransaction -ge 1500000000) { "#ef4444" } elseif ($NextTransaction -le 0) { "#94a3b8" } else { "#10b981" }
        $gapText = if ($TransactionGap -lt 0) { "n&atilde;o verificado" } else { "$TransactionGap" }
        $limitText = if ($NextTransaction -le 0) { "n&atilde;o verificado" } else { "$NextTransaction" }

        # v2.2.79: veredito visual (mesmo estilo dos cartoes de disco) antes dos numeros.
        $vCor = "#d97706"; $vIcone = "&#9888;"; $vRotulo = "ATEN&Ccedil;&Atilde;O"
        $vTexto = "O teste de restaura&ccedil;&atilde;o do backup n&atilde;o passou. O suporte precisa avaliar o banco."
        if ($PageErrors -gt 0 -or $RecordErrors -gt 0) {
            $vCor = "#dc2626"; $vIcone = "&#10006;"; $vRotulo = "BANCO COM DEFEITO"
            $vTexto = "Partes do banco do Sismotel est&atilde;o danificadas. Ele ainda abre, mas pode perder dados ou travar. O reparo deve ser feito pelo suporte, fora do hor&aacute;rio de movimento."
        } elseif ($NextTransaction -ge 1500000000) {
            $vCor = "#dc2626"; $vIcone = "&#10006;"; $vRotulo = "LIMITE DO BANCO"
            $vTexto = "O banco est&aacute; perto do limite de opera&ccedil;&otilde;es do Firebird. Precisa de manuten&ccedil;&atilde;o (backup e restaura&ccedil;&atilde;o) logo, antes que pare."
        }
        $vereditoHtml = "<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='margin:0 0 12px 0; border:1px solid #334155; border-radius:8px; background-color:#0f172a;'><tr><td width='118' align='center' valign='middle' bgcolor='$vCor' style='background-color:$vCor; color:#ffffff; padding:14px 6px; border-radius:7px 0 0 7px;'><div style='font-size:30px; line-height:1;'>$vIcone</div><div style='font-size:12.5px; font-weight:800; margin-top:6px;'>$vRotulo</div></td><td valign='middle' style='padding:12px 16px; color:#e2e8f0; font-size:14px; line-height:1.55;'>$vTexto</td></tr></table>"

        $auditAconteceu = if ($diagnosisHtml) {
            "No teste di&aacute;rio autom&aacute;tico do backup (03:30), o sistema identificou um aviso interno no banco de dados: <strong>$diagnosisHtml</strong>"
        } else {
            "No teste di&aacute;rio autom&aacute;tico do backup (03:30), o sistema identificou registros ou transa&ccedil;&otilde;es acumuladas no banco de dados que precisam de manuten&ccedil;&atilde;o preventiva."
        }
        $auditSeguro = "<strong>SIM, O SISMOTEL CONTINUA FUNCIONANDO NORMALMENTE.</strong> Este teste &eacute; feito em uma c&oacute;pia separada de madrugada, sem mexer no sistema em uso na recep&ccedil;&atilde;o."
        $auditFazer = if ($RecordErrors -gt 0 -or $PageErrors -gt 0) {
            "Agendar um hor&aacute;rio de menor movimento no motel para o suporte executar a limpeza/reparo preventivo do banco (<code>ReparadorFB.exe</code>)."
        } elseif ($NextTransaction -ge 1500000000) {
            "Agendar manuten&ccedil;&atilde;o preventiva com o suporte para reiniciar o contador de transa&ccedil;&otilde;es do banco (<code>fixtranslimit.exe</code>)."
        } else {
            "Acessar o servidor via AnyDesk/TeamViewer em hor&aacute;rio tranquilo para conferir o log do teste."
        }

        $htmlBody = @"
<!DOCTYPE html>
<html lang="pt-BR">
<head>
  <meta http-equiv="Content-Type" content="text/html; charset=utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1.0">
  <title>MEC Shield - Teste Di&aacute;rio do Banco</title>
</head>
<body bgcolor="#090d16" style="margin:0; padding:0; background-color:#090d16; font-family:'Segoe UI', -apple-system, BlinkMacSystemFont, Roboto, Helvetica, Arial, sans-serif; color:#f8fafc;">
  <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#090d16" style="background-color:#090d16; padding:25px 10px;">
    <tr>
      <td align="center">
        <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#111827" style="max-width:660px; background-color:#111827; border-radius:12px; overflow:hidden; border:1px solid #1e293b; box-shadow:0 20px 25px -5px rgba(0, 0, 0, 0.7);">
          
          <!-- BANNER OFICIAL MEC -->
          <tr>
            <td align="center" bgcolor="#0f172a" style="background-color:#0f172a; padding:0; margin:0; line-height:0;">
              <img src="cid:mec_header" alt="MEC Shield Enterprise" width="660" style="display:block; width:100%; max-width:660px; height:auto; border:0;" />
            </td>
          </tr>

          <!-- FAIXA DE STATUS PRINCIPAL -->
          <tr>
            <td bgcolor="#b91c1c" style="background-color:#b91c1c; color:#ffffff; padding:13px 28px; font-weight:800; font-size:14.5px; letter-spacing:0.5px; text-transform:uppercase;">
              &#9679; TESTE PREVENTIVO DO BANCO &bull; $headlineHtml
            </td>
          </tr>

          <!-- QUADRO RESUMO NO TOPO (3 PERGUNTAS DIRETAS) -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:18px 28px 8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#0f172a" style="background-color:#0f172a; border:1px solid #334155; border-left:6px solid #b91c1c; border-radius:8px;">
                <tr><td style="padding:14px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE ACONTECEU</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:#ffffff; font-size:15.5px; line-height:1.55;">$auditAconteceu</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O SISMOTEL EST&Aacute; FUNCIONANDO NORMALMENTE?</td></tr>
                <tr><td style="padding:0 18px 12px 18px; color:#a7f3d0; font-size:15.5px; line-height:1.55;">$auditSeguro</td></tr>
                <tr><td style="padding:2px 18px 2px 18px; color:#94a3b8; font-size:12px; font-weight:800; letter-spacing:0.6px;">O QUE FAZER AGORA</td></tr>
                <tr><td style="padding:0 18px 14px 18px; color:#ffffff; font-size:15.5px; line-height:1.55;">$auditFazer</td></tr>
              </table>
            </td>
          </tr>

          <!-- CARD 1: DADOS DO CLIENTE & ACESSO REMOTO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#38bdf8; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 1. DADOS DO CLIENTE E ACESSO REMOTO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px;">
                    <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="font-size:14px; color:#ffffff;">
                      <tr>
                        <td width="36%" bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Cliente / Motel:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-weight:800; color:#ffffff; font-size:16px;">$(ConvertTo-HtmlSafe $cleanClient)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Servidor:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-weight:700; color:#38bdf8; font-size:14.5px;">$hostName</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">AnyDesk ID:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0;">$($remoteBadges.AnyDesk)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">TeamViewer ID:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0;">$($remoteBadges.TeamViewer)</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Banco Verificado:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; font-family:Consolas,monospace; font-size:13px; color:#cbd5e1; word-break:break-all;">$DbPath</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#94a3b8; font-weight:600;">Data da Verifica&ccedil;&atilde;o:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:6px 0; color:#cbd5e1; font-size:13.5px;">$timestampNow</td>
                      </tr>
                    </table>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 2: RESULTADO DO TESTE DO BANCO -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#f87171; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 2. RESULTADO DO TESTE DE SA&Uacute;DE DO BANCO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px;">
                    $vereditoHtml
                    <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="font-size:14px; color:#e2e8f0;">
                      <tr>
                        <td width="58%" bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; color:#cbd5e1;">Registros que precisam de reparo (Record Errors):</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; font-family:Consolas,monospace; font-weight:800; font-size:15px; color:$recordColor;">$recordText</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; color:#cbd5e1;">P&aacute;ginas do banco com falha (Page Errors):</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; font-family:Consolas,monospace; font-weight:800; font-size:15px; color:$pageColor;">$pageText</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; color:#cbd5e1;">Opera&ccedil;&otilde;es pendentes acumuladas (Transaction Gap):</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; font-family:Consolas,monospace; font-weight:800; font-size:15px; color:$gapColor;">$gapText</td>
                      </tr>
                      <tr>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; color:#cbd5e1;">Contador total de opera&ccedil;&otilde;es do banco:</td>
                        <td bgcolor="#1e293b" style="background-color:#1e293b; padding:7px 0; font-family:Consolas,monospace; font-weight:700; font-size:14.5px; color:$limitColor;">$limitText</td>
                      </tr>
                    </table>
                    <div style="margin-top:8px; font-size:12.5px; color:#94a3b8; line-height:1.5;">Como ler: <strong>Registros</strong> e <strong>P&aacute;ginas com falha</strong> devem ser 0 (acima de 0 = parte do banco danificada). Opera&ccedil;&otilde;es pendentes altas s&oacute; deixam o banco mais lento. O contador total s&oacute; preocupa perto de 2 bilh&otilde;es.</div>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- CARD 3: COMO RESOLVER -->
          <tr>
            <td bgcolor="#111827" style="background-color:#111827; padding:8px 28px;">
              <table role="presentation" border="0" cellpadding="0" cellspacing="0" width="100%" bgcolor="#1e293b" style="background-color:#1e293b; border:1px solid #334155; border-radius:8px; overflow:hidden;">
                <tr>
                  <td bgcolor="#0f172a" style="background-color:#0f172a; padding:11px 16px; border-bottom:1px solid #334155;">
                    <span style="color:#fbbf24; font-size:12.5px; font-weight:800; text-transform:uppercase; letter-spacing:0.5px;">[ 3. COMO RESOLVER PASSO A PASSO ]</span>
                  </td>
                </tr>
                <tr>
                  <td bgcolor="#1e293b" style="background-color:#1e293b; padding:16px 18px; font-size:13.5px; color:#cbd5e1; line-height:1.7;">
                    <div style="margin-bottom:8px;">
                      <strong style="color:#fbbf24;">1. Acessar o Servidor:</strong> Conecte no servidor (AnyDesk <strong>$AnyDeskId</strong> ou TeamViewer <strong>$TeamViewerId</strong>).
                    </div>
                    <div style="margin-bottom:8px;">
                      <strong style="color:#fbbf24;">2. Se houver Registros ou P&aacute;ginas com falha:</strong> Agende um hor&aacute;rio de pouco movimento no motel e execute o utilit&aacute;rio <code>ReparadorFB.exe</code> para corrigir o banco.
                    </div>
                    <div>
                      <strong style="color:#fbbf24;">3. Conferir ap&oacute;s o reparo:</strong> Abra o painel do MEC Shield e clique em <strong>Auditar Banco</strong> para confirmar que Page Errors e Record Errors zeraram.
                    </div>
                  </td>
                </tr>
              </table>
            </td>
          </tr>

          <!-- DETALHES DO LOG (SNIPPET MONOSPACE) -->
          $(if (-not [string]::IsNullOrWhiteSpace($AuditLogSnippet)) {
          "<tr>
            <td bgcolor='#111827' style='background-color:#111827; padding:8px 28px 20px 28px;'>
              <div style='font-size:11px; color:#64748b; text-transform:uppercase; letter-spacing:0.5px; margin-bottom:4px;'>Detalhe t&eacute;cnico (para o suporte)</div>
              <div style='font-family:Consolas,monospace; font-size:11px; color:#64748b; line-height:1.5; white-space:pre-wrap; word-break:break-all;'>$AuditLogSnippet</div>
            </td>
          </tr>"
          })

          <!-- RODAPE CORPORATIVO -->
          <tr>
            <td bgcolor="#0a0e17" style="background-color:#0a0e17; padding:18px 28px; border-top:1px solid #1f2937; text-align:center;">
              <p style="margin:0; font-size:12.5px; color:#94a3b8; font-weight:600;">
                MEC Shield Enterprise v$($script:EngineVersion) &bull; FIBS Prote&ccedil;&atilde;o 24/7 &bull; Desenvolvido por Rodrigo
              </p>
              <p style="margin:5px 0 0 0; font-size:11.5px; color:#64748b;">
                Powered by MEC Tecnologias Corporativas &bull; Auditoria Preventiva Di&aacute;ria
              </p>
            </td>
          </tr>

        </table>
      </td>
    </tr>
  </table>
</body>
</html>
"@

        $mail = New-Object System.Net.Mail.MailMessage
        $mail.From = New-Object System.Net.Mail.MailAddress($sender, "MEC Shield - Auditoria Sismotel", [System.Text.Encoding]::UTF8)
        # Aceita varios destinatarios separados por ; ou , (antes, um unico valor com
        # separador lancava excecao e derrubava a notificacao inteira).
        foreach ($dest in ($recipient -split '[;,]')) {
            $d = $dest.Trim()
            if (-not [string]::IsNullOrWhiteSpace($d)) {
                try { $mail.To.Add($d) } catch { Log-Message "Aviso: destinatario invalido ignorado: '$d'" }
            }
        }
        if ($mail.To.Count -eq 0) { Log-Message "ERRO: nenhum destinatario valido em '$recipient'. E-mail nao enviado."; return }
        $mail.Subject = "[MEC Shield] Alerta do banco Sismotel: $Headline - $cleanClient ($hostName)"
        $mail.SubjectEncoding = [System.Text.Encoding]::UTF8
        $mail.BodyEncoding = [System.Text.Encoding]::UTF8
        $mail.HeadersEncoding = [System.Text.Encoding]::UTF8

        $ct = New-Object System.Net.Mime.ContentType("text/html; charset=utf-8")
        $altView = [System.Net.Mail.AlternateView]::CreateAlternateViewFromString($htmlBody, [System.Text.Encoding]::UTF8, $ct.MediaType)
        $altView.ContentType = $ct

        $bannerPath = Get-BestBannerPath -preferredType "AUDIT"
        if ($bannerPath -and (Test-Path $bannerPath)) {
            $res = New-Object System.Net.Mail.LinkedResource($bannerPath, "image/png")
            $res.ContentId = "mec_header"
            $altView.LinkedResources.Add($res)
        }
        $mail.AlternateViews.Add($altView)
        Add-MecMailDeliverability -Mail $mail -Sender $sender -HtmlBody $htmlBody

        Send-MailWithRetry -Mail $mail -SmtpServer $smtpServer -Port $port -UseSsl $useSsl -Pref $pref -Essential
        try { $mail.Dispose() } catch {}

        if ($global:mailSent) {
            Log-Message "E-mail de ALERTA CRITICO DE BANCO enviado com sucesso para: $recipient"
        } else {
            Log-Message "ATENCAO: o e-mail de ALERTA CRITICO DE BANCO NAO pode ser entregue. O cooldown nao sera armado, para que a proxima rotina tente avisar novamente."
        }
    } catch {
        Log-Message "Aviso: Falha ao enviar e-mail de alerta de banco: $_"
    }
}

# ------------------------------------------------------------------------------
# Classificadores das saidas do Firebird (funcoes puras, cobertas pelo Pester).
# Regra de ouro: "nao consegui verificar" NUNCA vira "banco integro".
# ------------------------------------------------------------------------------
function Test-FirebirdAccessProblem {
    param([string]$Text)
    if ([string]::IsNullOrWhiteSpace($Text)) { return $false }
    return ($Text -match 'user name and password|password are not defined|Unable to complete network request|connection rejected|unavailable database|no permission for|Access is denied|Acesso negado|login|cannot attach|lock time-out')
}

function Get-GstatHeaderInfo {
    param([string]$Output)
    $info = (New-Object PSObject -Property @{ Ok = $false; Oldest = [long]0; Next = [long]0; Gap = [long]0; Reason = "" })
    $mOld = [regex]::Match("$Output", 'Oldest transaction\s+(\d+)')
    $mNext = [regex]::Match("$Output", 'Next transaction\s+(\d+)')
    if ($mOld.Success -and $mNext.Success) {
        $info.Ok = $true
        $info.Oldest = [long]$mOld.Groups[1].Value
        $info.Next = [long]$mNext.Groups[1].Value
        $info.Gap = $info.Next - $info.Oldest
    } else {
        $trecho = "$Output".Trim()
        if ($trecho.Length -gt 300) { $trecho = $trecho.Substring(0, 300) }
        $info.Reason = "gstat -h nao retornou o cabecalho do banco (saida: '$trecho')."
    }
    return $info
}

# Restauracao em que TODOS os dados voltaram e so indices/chaves nao reativaram.
# Causa tipica: registro orfao ou duplicado no banco de producao (indice danificado
# no banco ativo deixou passar). gfix -v nao acusa isso: e logico, nao fisico.
# O gbak termina com "Database is not online due to failure to activate one or more
# indices"; qualquer ERROR que nao seja de chave/indice desqualifica.
function Test-IndexOnlyRestoreFailure {
    param([string]$Output)
    if (-not ("$Output" -match '(?i)failure to activate one or more indices')) { return $false }
    $chave = '(?i)violation of FOREIGN KEY|Foreign key reference target does not exist|Foreign key references are present|violation of PRIMARY or UNIQUE KEY|attempt to store duplicate value|Problematic key value'
    foreach ($linha in @("$Output" -split "`r?`n")) {
        if ($linha -match '(?i)ERROR' -and -not ($linha -match $chave)) { return $false }
    }
    return $true
}

# Extrai do log do gbak os indices que nao reativaram, a tabela e o valor problematico.
function Get-InactiveIndexDetails {
    param([string]$Output)
    $indices = @([regex]::Matches("$Output", '(?i)cannot commit index\s+"?([A-Za-z0-9_$]+)') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    $tabelas = @([regex]::Matches("$Output", '(?i)on table\s+"([^"]+)"') | ForEach-Object { $_.Groups[1].Value } | Select-Object -Unique)
    $chaves = @([regex]::Matches("$Output", '(?i)Problematic key value is\s+\(([^\r\n]+?)\)\s*(?:$|\r|\n)') | ForEach-Object { $_.Groups[1].Value.Trim() } | Select-Object -Unique)
    $tipo = "registro inconsistente"
    if ("$Output" -match '(?i)Foreign key reference target does not exist') { $tipo = "registro orfao (aponta para cadastro inexistente)" }
    elseif ("$Output" -match '(?i)duplicate value|PRIMARY or UNIQUE KEY') { $tipo = "registro duplicado em chave unica" }
    $partes = @()
    $partes += "Indice(s): " + $(if ($indices.Count -gt 0) { $indices -join ", " } else { "nao identificado no log" })
    if ($tabelas.Count -gt 0) { $partes += "Tabela(s): " + ($tabelas -join ", ") }
    if ($chaves.Count -gt 0) { $partes += "Valor: " + ($chaves -join "; ") }
    $partes += "Tipo: $tipo"
    # Consulta de conferencia no banco ativo. O "+ 0" impede o uso do indice, que pode estar danificado.
    $sql = ""
    $mKey = [regex]::Match("$(if ($chaves.Count -gt 0) { $chaves[0] })", '^"([A-Za-z0-9_$]+)"\s*=\s*(.+)$')
    if ($tabelas.Count -gt 0 -and $mKey.Success) {
        $valor = $mKey.Groups[2].Value.Trim()
        $cmp = if ($valor -match '^-?\d+$') { "$($mKey.Groups[1].Value) + 0 = $valor" } else { "$($mKey.Groups[1].Value) = $valor" }
        $sql = "SELECT COUNT(*) FROM $($tabelas[0]) WHERE $cmp"
    }
    return (New-Object PSObject -Property @{ Indexes = $indices; Tables = $tabelas; Keys = $chaves; Kind = $tipo; Sql = $sql; Summary = ($partes -join " | ") })
}

# Resultado da restauracao de teste (gbak -rep) na sandbox.
#  OK             : codigo 0, FDB criado e sem "ERROR" na saida
#  INCONCLUSIVO   : o Firebird recusou acesso (senha, servico, permissao)
#  INDICE_INATIVO : dados restaurados; so indice/chave nao reativou (dado inconsistente no banco ativo)
#  NAO_RESTAURAVEL: qualquer outra falha -> o arquivo de backup nao serve para desastre
function Get-RestoreVerdict {
    param($ExitCode, [bool]$FdbExists, [long]$FdbSize, [string]$Output)
    $temErro = ("$Output" -match '(?im)^\s*gbak:\s*ERROR|ERROR:')
    if ($ExitCode -eq 0 -and $FdbExists -and $FdbSize -gt 0 -and -not $temErro) {
        return (New-Object PSObject -Property @{ Verdict = "OK"; Reason = "Restauracao de teste concluida." })
    }
    if (Test-FirebirdAccessProblem $Output) {
        return (New-Object PSObject -Property @{ Verdict = "INCONCLUSIVO"; Reason = "O Firebird recusou a restauracao de teste por acesso/credencial (codigo $ExitCode)." })
    }
    if ($FdbExists -and $FdbSize -gt 0 -and (Test-IndexOnlyRestoreFailure $Output)) {
        $det = Get-InactiveIndexDetails $Output
        return (New-Object PSObject -Property @{ Verdict = "INDICE_INATIVO"; Details = $det; Reason = "Backup restaurou com todos os dados, mas indice/chave nao reativou por dado inconsistente no banco de producao ($($det.Summary)). Nao e corrupcao fisica." })
    }
    return (New-Object PSObject -Property @{ Verdict = "NAO_RESTAURAVEL"; Reason = "O backup mais recente NAO restaurou (gbak codigo $ExitCode, FDB criado: $FdbExists)." })
}

# Resultado da validacao gfix -v -full no banco restaurado.
function Get-GfixVerdict {
    param($ExitCode, [string]$Output)
    $rec = 0; $pag = 0
    $mRec = [regex]::Match("$Output", 'Number of record level errors\s*:\s*(\d+)')
    $mPag = [regex]::Match("$Output", 'Number of database page errors\s*:\s*(\d+)')
    if ($mRec.Success) { $rec = [int]$mRec.Groups[1].Value }
    if ($mPag.Success) { $pag = [int]$mPag.Groups[1].Value }
    $corrupcao = ("$Output" -match 'checksum error|wrong page type|corrupt')
    if ($corrupcao -and $pag -eq 0) { $pag = 1 }

    if ($rec -gt 0 -or $pag -gt 0) {
        return (New-Object PSObject -Property @{ Verdict = "CORROMPIDO"; RecordErrors = $rec; PageErrors = $pag; Reason = "gfix encontrou $rec erro(s) de registro e $pag erro(s) de pagina." })
    }
    if (($mRec.Success -or $mPag.Success) -and $ExitCode -eq 0) {
        return (New-Object PSObject -Property @{ Verdict = "OK"; RecordErrors = 0; PageErrors = 0; Reason = "gfix sem erros." })
    }
    # Firebird 2.5 nao imprime nada quando a validacao passa limpa.
    $semTextoDeErro = -not ("$Output" -match '(?i)error|failed|unable|denied|negado|falha|not found|nao encontrado')
    if ($ExitCode -eq 0 -and $semTextoDeErro) {
        return (New-Object PSObject -Property @{ Verdict = "OK"; RecordErrors = 0; PageErrors = 0; Reason = "gfix sem erros." })
    }
    if (Test-FirebirdAccessProblem $Output) {
        return (New-Object PSObject -Property @{ Verdict = "INCONCLUSIVO"; RecordErrors = 0; PageErrors = 0; Reason = "gfix nao conseguiu acessar o banco restaurado (codigo $ExitCode)." })
    }
    return (New-Object PSObject -Property @{ Verdict = "INCONCLUSIVO"; RecordErrors = 0; PageErrors = 0; Reason = "gfix terminou com codigo $ExitCode sem relatorio de validacao." })
}

# Le o cabecalho do banco ativo (gstat -h). Isolado em funcao para os testes.
function Invoke-GstatHeader {
    param([string]$GstatExe, [string]$DbPath, [hashtable]$Environment = @{})
    $saved = @{}
    foreach ($k in $Environment.Keys) { $saved[$k] = [Environment]::GetEnvironmentVariable($k, "Process"); [Environment]::SetEnvironmentVariable($k, [string]$Environment[$k], "Process") }
    try { return ((& "$GstatExe" -h "$DbPath" 2>&1 | ForEach-Object { "$_" }) -join "`r`n") }
    catch { return "$_" }
    finally { foreach ($k in $saved.Keys) { [Environment]::SetEnvironmentVariable($k, $saved[$k], "Process") } }
}

function Invoke-DatabaseHealthAudit {
    param (
        [string]$TaskName
    )
    $script:LastAuditVerdict = "INCONCLUSIVO"

    Log-Message "--------------------------------------------------------------------------------"
    Log-Message "[AUDITORIA DE SAUDE] Iniciando diagnostico preventivo de integridade do Sismotel..."

    if ($null -eq $global:configData) { $global:configData = Read-ConfigData }
    if ($null -eq $global:configData) {
        Log-Message "[AUDITORIA ERRO] Arquivo config.json nao pode ser carregado."
        return $script:LastAuditVerdict
    }

    $pref = $global:configData.Preferences
    $task = @($global:configData.Tasks) | Where-Object { $_.TaskName -eq $TaskName } | Select-Object -First 1
    if ($null -eq $task) {
        $task = @($global:configData.Tasks) | Select-Object -First 1
    }
    if ($null -eq $task) {
        Log-Message "[AUDITORIA ERRO] Nenhuma tarefa encontrada para auditoria."
        return $script:LastAuditVerdict
    }

    $clientName = if (-not [string]::IsNullOrWhiteSpace($pref.ClientName)) { $pref.ClientName } else { "CLIENTE SISMOTEL" }
    $anyDeskId = if (-not [string]::IsNullOrWhiteSpace($pref.AnyDeskId)) { $pref.AnyDeskId } else { "N&atilde;o configurado" }
    $teamViewerId = if (-not [string]::IsNullOrWhiteSpace($pref.TeamViewerId)) { $pref.TeamViewerId } else { "N&atilde;o configurado" }
    $gapThreshold = if ($null -ne $pref.AuditGapWarningThreshold -and $pref.AuditGapWarningThreshold -gt 0) { [int]$pref.AuditGapWarningThreshold } else { 200000 }

    $verdict = "OK"
    $motivos = @()
    # -1 = gfix/gstat nao rodou (o e-mail mostra "nao verificado" em vez de um 0 enganoso)
    $recordErrors = -1
    $pageErrors = -1
    $ressalvaIndice = $null
    $gfixLog = ""
    $oldestTrans = -1
    $nextTrans = -1
    $transGap = -1
    $dbSizeMB = 0

    # 1. Ferramentas Firebird
    $gbakExe = "$($task.GbakPath)"
    if ([string]::IsNullOrWhiteSpace($gbakExe) -or -not (Test-Path $gbakExe)) {
        foreach ($cand in @("C:\Program Files\Firebird\Firebird_2_5\bin\gbak.exe", "C:\Program Files (x86)\Firebird\Firebird_2_5\bin\gbak.exe")) {
            if (Test-Path $cand) { $gbakExe = $cand; break }
        }
    }
    $fbBinDir = if (-not [string]::IsNullOrWhiteSpace($gbakExe)) { Split-Path -Parent $gbakExe } else { "" }
    $gfixExe = Join-Path $fbBinDir "gfix.exe"
    $gstatExe = Join-Path $fbBinDir "gstat.exe"

    $dbUser = if (-not [string]::IsNullOrWhiteSpace($task.DbUser)) { $task.DbUser } else { "SYSDBA" }
    $dbPassRaw = if (-not [string]::IsNullOrWhiteSpace($task.DbPassword)) { $task.DbPassword } else { "masterkey" }
    $dbPass = Unprotect-String $dbPassRaw
    $fbEnv = Get-FirebirdEnvironment -User $dbUser -Password $dbPass

    $liveDb = "$($task.DatabasePath)"
    if (-not [string]::IsNullOrWhiteSpace($liveDb) -and -not (Test-Path $liveDb)) {
        if ($liveDb -like "C:\*" -and (Test-Path ("D:" + $liveDb.Substring(2)))) { $liveDb = "D:" + $liveDb.Substring(2) }
        elseif ($liveDb -like "D:\*" -and (Test-Path ("C:" + $liveDb.Substring(2)))) { $liveDb = "C:" + $liveDb.Substring(2) }
    }

    $sandboxDir = $null
    $sandboxDbPath = $null
    $extractedFbkPath = $null
    $zip = $null

    try {
        if ($null -eq $dbPass) {
            throw (New-Object System.InvalidOperationException("A senha do banco (DbPassword) esta criptografada para outro computador e nao abre neste servidor."))
        }
        if ([string]::IsNullOrWhiteSpace($gbakExe) -or -not (Test-Path $gbakExe) -or -not (Test-Path $gfixExe) -or -not (Test-Path $gstatExe)) {
            throw (New-Object System.InvalidOperationException("Ferramentas do Firebird (gbak/gfix/gstat) nao localizadas em '$fbBinDir'."))
        }

        # 2. ETAPA 1: cabecalho e transacoes no banco ativo (gstat -h, leitura rapida)
        Log-Message "[AUDITORIA] 1/4 - Analisando transacoes ativas via gstat -h (Zero Locks, 100% online)..."
        $gstatOut = Invoke-GstatHeader -GstatExe $gstatExe -DbPath $liveDb -Environment $fbEnv
        $hdr = Get-GstatHeaderInfo -Output $gstatOut
        if ($hdr.Ok) {
            $oldestTrans = $hdr.Oldest; $nextTrans = $hdr.Next; $transGap = $hdr.Gap
            Log-Message "[AUDITORIA] Metricas de Transacao: Oldest=$oldestTrans | Next=$nextTrans | Transaction Gap=$transGap (Alerta: $gapThreshold)"
            if ($transGap -ge $gapThreshold) {
                Log-Message "[AUDITORIA ALERTA] Transaction Gap elevado ($transGap)! Acumulo de transacoes sem commit detectado."
            }
            if ($nextTrans -ge 1500000000) {
                Log-Message "[AUDITORIA CRITICO] Next Transaction proximo ao limite de 32 bits ($nextTrans)! Executar fixtranslimit."
                $verdict = "LIMITE_TRANSACOES"
                $motivos += "O contador de transacoes ($nextTrans) esta perto do limite de 32 bits do Firebird 2.5. Ao atingir o limite o banco para de aceitar gravacoes."
            }
        } else {
            Log-Message "[AUDITORIA AVISO] $($hdr.Reason)"
            $motivos += $hdr.Reason
            $verdict = "INCONCLUSIVO"
        }

        # 3. ETAPA 2: ultimo backup local para restauracao de teste (priorizando discos locais antes de unidades do Google Drive)
        Log-Message "[AUDITORIA] 2/4 - Localizando ultimo arquivo de backup valido para teste fisico..."
        $localNonCloudDirs = @()
        $cloudDirs = @()
        $allCandidateDests = @()
        if ($null -ne $task.Destinations) { $allCandidateDests += @($task.Destinations) }
        foreach ($otherT in @($global:configData.Tasks)) {
            if ($null -ne $otherT -and $null -ne $otherT.Destinations) { $allCandidateDests += @($otherT.Destinations) }
        }
        $allCandidateDests += @("D:\BKP_SISMOTEL", "C:\BKP_SISMOTEL")
        foreach ($d in @($allCandidateDests | Select-Object -Unique)) {
            if ([string]::IsNullOrWhiteSpace($d) -or $d.StartsWith("\\") -or -not (Test-Path $d)) { continue }
            if (Test-IsGoogleDrivePath -Path $d) { $cloudDirs += $d } else { $localNonCloudDirs += $d }
        }

        $latestGz = $null
        foreach ($sd in $localNonCloudDirs) {
            $zips = @(Get-ChildItem -Path $sd -Filter "*.GZ" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } | Sort-Object LastWriteTime -Descending)
            if ($zips.Count -gt 0 -and ($null -eq $latestGz -or $zips[0].LastWriteTime -gt $latestGz.LastWriteTime)) { $latestGz = $zips[0] }
        }
        if ($null -eq $latestGz) {
            foreach ($sd in $cloudDirs) {
                $zips = @(Get-ChildItem -Path $sd -Filter "*.GZ" -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } | Sort-Object LastWriteTime -Descending)
                if ($zips.Count -gt 0 -and ($null -eq $latestGz -or $zips[0].LastWriteTime -gt $latestGz.LastWriteTime)) { $latestGz = $zips[0] }
            }
        }
        if ($null -eq $latestGz) {
            throw (New-Object System.InvalidOperationException("Nenhum arquivo .GZ de backup local foi encontrado para o teste de restauracao."))
        }
        Log-Message "[AUDITORIA] Arquivo de backup selecionado: $($latestGz.FullName) ($([math]::Round($latestGz.Length / 1MB, 2)) MB)"

        # 4. ETAPA 3: disco da sandbox
        $dbSizeMB = 0
        try { $dbSizeMB = [math]::Round(((Get-Item $liveDb -ErrorAction Stop).Length / 1MB), 2) }
        catch { $dbSizeMB = [math]::Round(($latestGz.Length / 1MB) * 1.3, 2) }
        $sandboxInfo = Get-OptimalSandboxDir -DbPath $liveDb -DbSizeMB $dbSizeMB -ConfiguredDestinations $task.Destinations
        if ($sandboxInfo.Status -eq "INSUFFICIENT_SPACE") {
            throw (New-Object System.InvalidOperationException("Nenhum disco com espaco suficiente (minimo $($sandboxInfo.RequiredMB) MB) e que aceite gravacao para a sandbox. O teste de restauracao nao foi feito."))
        }
        $sandboxDir = $sandboxInfo.Path
        Log-Message "[AUDITORIA] 3/4 - Ambiente Sandbox Isolado: $($sandboxInfo.Drive) | Caminho: $sandboxDir | Espaco Livre: $($sandboxInfo.FreeMB) MB"
        if (Test-Path $sandboxDir) {
            Get-ChildItem -Path $sandboxDir -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer } | Remove-Item -Force -ErrorAction SilentlyContinue
        } else {
            New-Item -ItemType Directory -Path $sandboxDir -Force -ErrorAction Stop | Out-Null
        }
        $sandboxDbPath = Join-Path $sandboxDir "audit_sandbox_$(Get-Date -Format 'yyyyMMdd_HHmmss').fdb"

        # Extrai o FBK - suporta ZIP (formato padrao FIBS) e GZIP nativo (ferramentas externas)
        Log-Message "[AUDITORIA] Extraindo .FBK do backup para o sandbox..."
        try { Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction SilentlyContinue } catch {}
        try { Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue } catch {}
        try {
            $gzFmt = Get-GzFileFormat -Path $latestGz.FullName
            Log-Message "[AUDITORIA] Formato detectado: $gzFmt ($($latestGz.Name))"

            if ($gzFmt -eq "ZIP") {
                $extractedFbkPath = $null
                if ($null -ne (Find-7zExe)) {
                    try {
                        Log-Message "[AUDITORIA] Extraindo com 7-Zip..."
                        $extractedFbkPath = Expand-7zArchive -ArchivePath $latestGz.FullName -DestDir $sandboxDir -Filter "*.fbk"
                    } catch {
                        Log-Message "[AUDITORIA] Aviso: Extracao com 7-Zip falhou ($($_.Exception.Message)). Usando fallback ZipFile..."
                        $extractedFbkPath = $null
                    }
                }
                if (-not $extractedFbkPath) {
                    $zip = [System.IO.Compression.ZipFile]::OpenRead($latestGz.FullName)
                    try {
                        $fbkEntry = $zip.Entries | Where-Object { $_.Name.EndsWith(".fbk", [StringComparison]::OrdinalIgnoreCase) } | Select-Object -First 1
                        if ($null -eq $fbkEntry) { throw "o arquivo .FBK nao existe dentro de $($latestGz.Name)" }
                        $extractedFbkPath = Join-Path $sandboxDir $fbkEntry.Name
                        [System.IO.Compression.ZipFileExtensions]::ExtractToFile($fbkEntry, $extractedFbkPath, $true)
                    } finally {
                        $zip.Dispose()
                    }
                }

            } elseif ($gzFmt -eq "GZIP") {
                # GZIP nativo: o nome do arquivo interno nao e acessivel sem descomprimir; usa o nome do .GZ trocando a extensao
                $fbkName = [System.IO.Path]::GetFileNameWithoutExtension($latestGz.Name) + ".fbk"
                $extractedFbkPath = Join-Path $sandboxDir $fbkName
                $fsIn  = [System.IO.File]::OpenRead($latestGz.FullName)
                $gzip  = New-Object System.IO.Compression.GZipStream($fsIn, [System.IO.Compression.CompressionMode]::Decompress)
                $fsOut = [System.IO.File]::Create($extractedFbkPath)
                try { $gzip.CopyTo($fsOut) }
                finally { $fsOut.Close(); $gzip.Close(); $fsIn.Close() }

            } elseif ($gzFmt -eq "RAR4" -or $gzFmt -eq "RAR5") {
                # Formato RAR (WinRAR) - extrai diretamente para o sandboxDir
                $extractedFbkPath = Expand-RarArchive -RarPath $latestGz.FullName -DestDir $sandboxDir

            } else {
                throw "Formato do arquivo nao reconhecido (nem ZIP, GZIP nem RAR): $($latestGz.Name)"
            }
        } catch {
            # Arquivo de backup que nem abre e, por definicao, um backup inutilizavel
            $verdict = "NAO_RESTAURAVEL"
            $motivos += "O arquivo $($latestGz.Name) nao pode ser aberto/extraido: $($_.Exception.Message)"
            throw
        } finally {
            if ($null -ne $zip) { try { $zip.Dispose() } catch {}; $zip = $null }
        }
        Log-Message "[AUDITORIA] Arquivo FBK extraido ($([math]::Round((Get-Item $extractedFbkPath).Length / 1MB, 2)) MB). Iniciando restauracao de teste (gbak -rep)..."

        # Restauracao de teste
        $gbakArgs = @("-rep", "-v", "`"$extractedFbkPath`"", "`"$sandboxDbPath`"")
        $rGbak = Invoke-ExternalTool -FilePath $gbakExe -Arguments ($gbakArgs -join " ") -Environment $fbEnv -TimeoutMs 7200000
        $saidaGbak = @("$($rGbak.StdOut)" -split "`r?`n")
        # Linhas de erro anteriores as 40 ultimas (o indice que falhou pode estar no meio do log)
        $errosAntes = @()
        if ($saidaGbak.Count -gt 40) {
            $errosAntes = @($saidaGbak[0..($saidaGbak.Count - 41)] | Where-Object { $_ -match '(?i)ERROR|cannot commit index' } | Select-Object -First 40)
        }
        $restoreText = "$($rGbak.StdErr)`n" + ((@($errosAntes) + @($saidaGbak | Select-Object -Last 40)) -join "`n")
        if ($rGbak.TimedOut) { $restoreText += "`nRestauracao de teste excedeu 2 horas e foi interrompida." }
        Remove-Item $extractedFbkPath -Force -ErrorAction SilentlyContinue; $extractedFbkPath = $null

        $fdbExists = Test-Path $sandboxDbPath
        $fdbSize = if ($fdbExists) { (Get-Item $sandboxDbPath).Length } else { 0 }
        $rv = Get-RestoreVerdict -ExitCode $rGbak.ExitCode -FdbExists $fdbExists -FdbSize $fdbSize -Output $restoreText
        if ($rv.Verdict -eq "INDICE_INATIVO") {
            # Dados completos; so indice/chave nao reativou. Nao e motivo de e-mail (decisao do
            # usuario, 04/10/2026): liga o banco da SANDBOX e segue para a validacao fisica, que
            # e quem decide se ha corrupcao de verdade.
            $ressalvaIndice = $rv.Details
            Log-Message "[AUDITORIA RESSALVA] $($rv.Reason)"
            if (-not [string]::IsNullOrWhiteSpace($ressalvaIndice.Sql)) {
                Log-Message "[AUDITORIA RESSALVA] Conferencia no banco ativo (sem usar o indice): $($ressalvaIndice.Sql). Correcao cabe ao suporte do Sismotel (Microtecs)."
            }
            $rOnline = Invoke-ExternalTool -FilePath $gfixExe -Arguments "-online `"$sandboxDbPath`"" -Environment $fbEnv -TimeoutMs 600000
            if ($rOnline.ExitCode -eq 0 -and -not $rOnline.TimedOut) {
                Log-Message "[AUDITORIA] Banco de sandbox colocado online (gfix -online) sem o(s) indice(s) inconsistente(s)."
                $rv = (New-Object PSObject -Property @{ Verdict = "OK"; Reason = "Restauracao de teste concluida com ressalva de indice." })
            } else {
                $rv = (New-Object PSObject -Property @{ Verdict = "INCONCLUSIVO"; Reason = "Restauracao com indice inativo e gfix -online falhou na sandbox (codigo $($rOnline.ExitCode)): $("$($rOnline.StdErr)$($rOnline.StdOut)".Trim())" })
            }
        }
        if ($rv.Verdict -ne "OK") {
            $gfixLog = $restoreText
            if ($rv.Verdict -eq "NAO_RESTAURAVEL") { $verdict = "NAO_RESTAURAVEL" } elseif ($verdict -eq "OK") { $verdict = "INCONCLUSIVO" }
            $motivos += $rv.Reason
            Log-Message "[AUDITORIA FALHA] $($rv.Reason)"
        } else {
            Log-Message "[AUDITORIA] Banco restaurado na sandbox com sucesso ($([math]::Round($fdbSize / 1MB, 2)) MB). Arquivo de backup 100% legivel!"

            # 5. ETAPA 4: validacao profunda (gfix -v -full -no_update)
            Log-Message "[AUDITORIA] 4/4 - Executando gfix -v -full -no_update no banco de sandbox isolado..."
            $rGfix = Invoke-ExternalTool -FilePath $gfixExe -Arguments "-v -full -no_update `"$sandboxDbPath`"" -Environment $fbEnv -TimeoutMs 3600000
            $gfixLog = "$($rGfix.StdErr)$($rGfix.StdOut)"
            if ($rGfix.TimedOut) { $gfixLog += "`nValidacao gfix excedeu 1 hora e foi interrompida." }

            $gv = Get-GfixVerdict -ExitCode $rGfix.ExitCode -Output $gfixLog
            $recordErrors = $gv.RecordErrors
            $pageErrors = $gv.PageErrors
            Log-Message "[AUDITORIA] Resultado da Verificacao Fisica: Record Errors = $recordErrors | Page Errors = $pageErrors ($($gv.Reason))"
            if ($gv.Verdict -eq "CORROMPIDO") {
                $verdict = "CORROMPIDO"; $motivos += $gv.Reason
                if ($null -ne $ressalvaIndice) { $motivos += "Alem disso, a restauracao nao reativou indice/chave: $($ressalvaIndice.Summary)." }
            } elseif ($gv.Verdict -eq "INCONCLUSIVO") {
                $recordErrors = -1; $pageErrors = -1
                if ($verdict -eq "OK") { $verdict = "INCONCLUSIVO" }
                $motivos += $gv.Reason
            }
        }
    } catch {
        $msg = if ($_.Exception) { $_.Exception.Message } else { "$_" }
        Log-Message "[AUDITORIA ERRO] $msg"
        if ($verdict -eq "OK") { $verdict = "INCONCLUSIVO" }
        if (-not ($motivos | Where-Object { "$_".Contains($msg) })) { $motivos += $msg }
        if ([string]::IsNullOrWhiteSpace($gfixLog)) { $gfixLog = $msg }
    } finally {
        # 6. LIMPEZA COMPLETA E GARANTIDA DO AMBIENTE SANDBOX
        if ($null -ne $zip) { try { $zip.Dispose() } catch {} }
        if (-not [string]::IsNullOrWhiteSpace($sandboxDir) -and (Split-Path $sandboxDir -Leaf) -eq "_temp_audit" -and (Test-Path $sandboxDir)) {
            Log-Message "[AUDITORIA] Limpando ambiente sandbox temporario..."
            Remove-Item $sandboxDir -Recurse -Force -ErrorAction SilentlyContinue
            Log-Message "[AUDITORIA] Limpeza da sandbox concluida."
        }
    }

    # 7. REGISTRO E NOTIFICACAO (Zero Spam, mas nunca silencio diante de risco real)
    $script:LastAuditVerdict = $verdict
    $auditState = Get-AuditState
    $auditState.LastAuditDate = (Get-Date -Format "yyyy-MM-dd")
    $auditState.LastResult = $verdict
    $auditState.LastTransactionGap = [long]$transGap
    $diagnostico = ($motivos | Select-Object -Unique) -join " "

    $headline = $null
    if ($verdict -eq "OK") {
        $auditState.ConsecutiveInconclusive = 0
        $auditState.ConsecutiveNotRestorable = 0
        $gapTxt = if ($transGap -ge $gapThreshold) { "Transaction Gap em $transGap (notificacao de e-mail silenciada)." } else { "Transaction Gap normal ($transGap)." }
        if ($null -ne $ressalvaIndice) {
            $auditState.LastIndexWarning = $ressalvaIndice.Summary
            $auditState.LastIndexWarningDate = (Get-Date -Format "yyyy-MM-dd")
            Log-Message "[AUDITORIA OK COM RESSALVA] Backup restaurado com todos os dados e banco FISICAMENTE INTEGRO (0 erros de registro, 0 de pagina), mas indice/chave nao reativou: $($ressalvaIndice.Summary). Em desastre: restaurar e rodar gfix -online. $gapTxt"
            Log-Message "[AUDITORIA ZERO SPAM] Dado inconsistente sem corrupcao fisica nao gera e-mail."
        } else {
            $auditState.LastIndexWarning = ""
            $auditState.LastIndexWarningDate = ""
            Log-Message "[AUDITORIA 100% SUCESSO] Backup restaurado e banco FISICAMENTE INTEGRO! 0 erros de registro, 0 erros de paginas. $gapTxt"
            Log-Message "[AUDITORIA ZERO SPAM] Operacao 100% silenciosa no e-mail conforme politica corporativa."
        }
    } elseif ($verdict -eq "INCONCLUSIVO") {
        $auditState.ConsecutiveInconclusive = [int]$auditState.ConsecutiveInconclusive + 1
        $auditState.ConsecutiveNotRestorable = 0
        Log-Message "[AUDITORIA INCONCLUSIVA] A integridade NAO foi comprovada hoje ($($auditState.ConsecutiveInconclusive) dia(s) seguido(s)). Motivo: $diagnostico"
        # Zero Spam: auditoria inconclusiva (ex.: falta de espaco para sandbox) nunca envia e-mail.
        if ($auditState.ConsecutiveInconclusive -ge 2 -and -not (Test-WithinCooldown -Timestamp $auditState.LastInconclusiveAlert -Hours 20)) {
            Log-Message "[AUDITORIA ZERO SPAM] Auditoria inconclusiva registrada apenas em log local (sem envio de e-mail: alerta de banco restrito a Page/Record Errors)."
        }
    } elseif ($verdict -eq "NAO_RESTAURAVEL") {
        # Anti-spam: um GZ corrompido por backup interrompido e transitorio (o proximo ciclo corrige).
        # So alerta apos 2 dias consecutivos, igual ao INCONCLUSIVO.
        $auditState.ConsecutiveInconclusive = 0
        $auditState.ConsecutiveNotRestorable = [int]$auditState.ConsecutiveNotRestorable + 1
        Log-Message "[AUDITORIA NAO_RESTAURAVEL] Backup nao restauravel hoje ($($auditState.ConsecutiveNotRestorable) dia(s) seguido(s)). Motivo: $diagnostico"
        if ($auditState.ConsecutiveNotRestorable -ge 2 -and -not (Test-WithinCooldown -Timestamp $auditState.LastNotRestorableAlert -Hours 20)) {
            $headline = "BACKUP NAO RESTAURAVEL"
        } else {
            $motivo = if ($auditState.ConsecutiveNotRestorable -lt 2) { "aguardando reconfirmacao no proximo ciclo antes de notificar" } else { "cooldown de alerta ainda ativo (menos de 20h desde o ultimo envio)" }
            Log-Message "[AUDITORIA ZERO SPAM] NAO_RESTAURAVEL dia $($auditState.ConsecutiveNotRestorable): $motivo."
        }
    } else {
        # CORROMPIDO, LIMITE_TRANSACOES e outros: risco real e urgente, disparo imediato.
        $auditState.ConsecutiveInconclusive = 0
        $auditState.ConsecutiveNotRestorable = 0
        $headline = switch ($verdict) {
            "CORROMPIDO"        { "CORRUPCAO FISICA DETECTADA NO FIREBIRD" }
            "LIMITE_TRANSACOES" { "LIMITE DE TRANSACOES DO FIREBIRD PROXIMO" }
            default             { "ANOMALIA DETECTADA NO FIREBIRD" }
        }
        Log-Message "[AUDITORIA ALERTA CRITICO] $headline. $diagnostico Disparando notificacao para a equipe tecnica..."
    }

    if ($null -ne $headline) {
        $global:mailSent = $false
        # CooldownHours e LastAlertTimestamp: dupla protecao contra envios duplicados.
        # NAO_RESTAURAVEL: 20h (ja controlado pelo contador, mas a funcao
        # tambem se auto-defende caso seja chamada forcadamente mais de uma vez no mesmo dia).
        # CORROMPIDO/LIMITE_TRANSACOES: sem cooldown (risco real e urgente, sempre dispara).
        $alertCooldownH = switch ($verdict) {
            # INCONCLUSIVO e silencioso (Zero-Spam v2.2.75)
            "NAO_RESTAURAVEL" { 20 }
            default           { 0 }
        }
        $alertLastTs = switch ($verdict) {
            # INCONCLUSIVO nao dispara e-mail
            "NAO_RESTAURAVEL" { $auditState.LastNotRestorableAlert }
            default           { $null }
        }
        Send-AuditAlertNotification -ClientName $clientName -AnyDeskId $anyDeskId -TeamViewerId $teamViewerId -DbPath $liveDb -RecordErrors $recordErrors -PageErrors $pageErrors -TransactionGap $transGap -NextTransaction $nextTrans -AuditLogSnippet $gfixLog -Headline $headline -Diagnosis $diagnostico -CooldownHours $alertCooldownH -LastAlertTimestamp "$alertLastTs"
        if ($verdict -eq "INCONCLUSIVO" -and $global:mailSent) {
            $auditState.LastInconclusiveAlert = (Get-Date).ToString("o")
        }
        if ($verdict -eq "NAO_RESTAURAVEL" -and $global:mailSent) {
            $auditState.LastNotRestorableAlert = (Get-Date).ToString("o")
        }
    }
    try {
        $hwPaths = @($liveDb)
        if ($null -ne $task.Destinations) { $hwPaths += @($task.Destinations) }
        $hwCheck = Test-ProactiveDiskDanger -Paths $hwPaths
        if ($null -ne $hwCheck) {
            Log-Message "[AUDITORIA DISCOS] $($hwCheck.CrystalReport)"
            Write-DiskHealthHistory -Disks $hwCheck.CrystalDisks
        }
        if ($null -ne $hwCheck -and $hwCheck.HasDanger) {
            Log-Message "[AUDITORIA ALERTA HARDWARE] $($hwCheck.Summary)"
            $saudeAud = Get-StorageHealthReport -Paths $hwPaths -Days 7
            # v2.2.79: texto proprio (antes comecava com "LEITURA INSTAVEL" e o e-mail
            # mostrava o diagnostico de backup refeito, que nao aconteceu).
            $relHw = "ALERTA PREVENTIVO DE DISCO na auditoria diaria: $($hwCheck.Summary)`n`nSAUDE DO ARMAZENAMENTO:`n$saudeAud"
            $auditTaskName = if (-not [string]::IsNullOrWhiteSpace($task.TaskName)) { $task.TaskName } else { $TaskName }
            $cardsHw = ""
            try { $cardsHw = Get-DiskHealthCardsHtml -Disks $hwCheck.CrystalDisks -DbPath $liveDb -Destinations @($task.Destinations) } catch {}
            Send-BackupNotification -Status "AVISO_HARDWARE" -SubjectInfo "Alerta Preventivo de Disco ($auditTaskName)" -BodyDetails $relHw -DbPath $liveDb -DbSize "$dbSizeMB" -HardwareSmartFail ([bool]$hwCheck.SmartFail) -PreventiveAudit $true -AlertSeverity ([int]$hwCheck.Severity) -AlertMetric ([long]$hwCheck.BadSectors) -VisualHtml $cardsHw
        } elseif ($null -ne $hwCheck) {
            # Discos bons de novo: depois de 7 dias seguidos sem problema (ex.: disco trocado)
            # a escada do aviso preventivo zera, e um problema novo volta a avisar do 1o e-mail.
            try {
                $stOk = Get-TaskNotificationState -TaskName $TaskName
                if ([int]$stOk.PrevDiskSent -gt 0) {
                    if ([string]::IsNullOrWhiteSpace("$($stOk.PrevDiskOkSince)")) {
                        $stOk.PrevDiskOkSince = (Get-Date).ToString("o")
                    } elseif (((Get-Date) - [DateTime]::Parse("$($stOk.PrevDiskOkSince)")).TotalDays -ge 7) {
                        $stOk.PrevDiskSent = 0; $stOk.PrevDiskLast = $null; $stOk.PrevDiskSeverity = 0; $stOk.PrevDiskSectors = -1; $stOk.PrevDiskOkSince = $null
                        Log-Message "[AUDITORIA DISCOS] Discos saudaveis ha 7 dias: aviso preventivo de disco encerrado (sem e-mail)."
                    }
                    Save-TaskNotificationState -TaskName $TaskName -State $stOk
                }
            } catch {}
        }
    } catch {}
    # v2.2.79: desligamentos inesperados do servidor (energia/fonte/tela azul) nos ultimos 7 dias.
    try {
        $desl = @(Get-ShutdownHistory -Days 7)
        Write-ShutdownHistory -Records $desl
        $pwr = Test-UnexpectedShutdownDanger -Records $desl
        Log-Message "[AUDITORIA ENERGIA] Desligamentos inesperados em 7 dias: $($pwr.Count) (energia $($pwr.Energia), tela azul $($pwr.TelaAzul), botao $($pwr.Botao)); programados: $($pwr.Programados)."
        if ($pwr.HasDanger) {
            $detPwr = @("DESLIGAMENTOS INESPERADOS: $($pwr.Count) em 7 dias.")
            foreach ($r in @($pwr.Records)) { $detPwr += "$(([datetime]$r.When).ToString('dd/MM/yyyy HH:mm:ss')) | $($r.Kind) | $($r.Cause) | $($r.Source)" }
            Send-BackupNotification -Status "AVISO_ENERGIA" -SubjectInfo "Desligamentos inesperados do servidor" -BodyDetails ($detPwr -join "`n") -DbPath $liveDb -DbSize "$dbSizeMB" -AlertSeverity ([int]$pwr.Severity) -AlertMetric ([long]$pwr.Count) -VisualHtml (Get-ShutdownTimelineHtml -Check $pwr)
        } else {
            $stPwr = Get-TaskNotificationState -TaskName $TaskName
            if ([int]$stPwr.PwrSent -gt 0) {
                if ([string]::IsNullOrWhiteSpace("$($stPwr.PwrOkSince)")) {
                    $stPwr.PwrOkSince = (Get-Date).ToString("o")
                } elseif (((Get-Date) - [DateTime]::Parse("$($stPwr.PwrOkSince)")).TotalDays -ge 7) {
                    $stPwr.PwrSent = 0; $stPwr.PwrLast = $null; $stPwr.PwrSeverity = 0; $stPwr.PwrCount = -1; $stPwr.PwrOkSince = $null
                    Log-Message "[AUDITORIA ENERGIA] 7 dias sem desligamentos fora do normal: aviso encerrado (sem e-mail)."
                }
                Save-TaskNotificationState -TaskName $TaskName -State $stPwr
            }
        }
    } catch {}
    # v2.2.80: saude preventiva do espaco livre nos discos fixos do servidor (ex.: C: apertado
    # mesmo sem nenhuma rotina de backup apontada para ele). No maximo 2 avisos e para.
    try {
        $allCfgDests = @()
        if ($null -ne $global:configData -and $null -ne $global:configData.Tasks) {
            foreach ($tkSp in @($global:configData.Tasks)) {
                if ($null -ne $tkSp.Destinations) { $allCfgDests += @($tkSp.Destinations) }
            }
        } elseif ($null -ne $task.Destinations) {
            $allCfgDests = @($task.Destinations)
        }
        Invoke-LowDiskSpaceCheck -DbPath $liveDb -AllDestinations $allCfgDests -DbSizeMB $dbSizeMB | Out-Null
    } catch {}
    Save-AuditState -State $auditState
    Log-Message "--------------------------------------------------------------------------------"
    return $verdict
}

# ==============================================================================
# CAMADA OFICIAL DE AUTO-UPDATE EM NUVEM (MEC LIVEUPDATE VIA GITHUB)
# ==============================================================================
# ------------------------------------------------------------------------------
# Seguranca do LiveUpdate: o manifesto (version.json) precisa estar ASSINADO com a
# chave privada da MEC (RSA/SHA-256). O servidor so conhece a chave PUBLICA
# (liveupdate_pubkey.xml, instalada junto com o sistema). Assim, mesmo que o
# repositorio publico seja comprometido, ninguem consegue fazer os servidores dos
# clientes executarem um instalador falso como SYSTEM.
# Ferramentas: tools\liveupdate_gerar_chaves.ps1 e tools\liveupdate_assinar_release.ps1
# ------------------------------------------------------------------------------
function Get-LiveUpdatePayload {
    param($Manifest)
    $setupSha = "$($Manifest.setupSha256)".Trim().ToUpperInvariant()
    $engineSha = "$($Manifest.engineSha256)".Trim().ToUpperInvariant()
    return "MECSHIELD-LIVEUPDATE|v1|$("$($Manifest.version)".Trim())|$setupSha|$engineSha"
}

function Test-LiveUpdateSignature {
    param([string]$PublicKeyXml, [string]$Payload, [string]$SignatureBase64)
    if ([string]::IsNullOrWhiteSpace($PublicKeyXml) -or [string]::IsNullOrWhiteSpace($SignatureBase64)) { return $false }
    try {
        $data = [System.Text.Encoding]::UTF8.GetBytes($Payload)
        $sig = [Convert]::FromBase64String($SignatureBase64.Trim())
        try {
            $rsa = [System.Security.Cryptography.RSA]::Create()
            $rsa.FromXmlString($PublicKeyXml)
            return [bool]$rsa.VerifyData($data, $sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256, [System.Security.Cryptography.RSASignaturePadding]::Pkcs1)
        } catch {
            # .NET Framework sem a API moderna (HashAlgorithmName/RSASignaturePadding)
            $csp = New-Object System.Security.Cryptography.RSACryptoServiceProvider
            $csp.PersistKeyInCsp = $false
            $csp.FromXmlString($PublicKeyXml)
            return [bool]$csp.VerifyData($data, "SHA256", $sig)
        }
    } catch {
        return $false
    }
}

# Decide se deve tentar atualizar. Nunca repete a MESMA versao remota em menos de
# 24h: se algo impedir o motor de reconhecer a nova versao, o servidor nao fica
# reinstalando o pacote a cada rotina (causa da reinstalacao silenciosa em loop).
function Test-LiveUpdateAttemptAllowed {
    param($State, [string]$RemoteVersion, [switch]$Force)
    if ($Force) { return $true }
    if ("$($State.LastUpdateAttemptVersion)" -ne $RemoteVersion) { return $true }
    return -not (Test-WithinCooldown -Timestamp $State.LastUpdateAttemptAt -Hours 24)
}

function Invoke-MecLiveUpdate {
    param (
        [switch]$Force = $false
    )

    $engineVersion = $script:EngineVersion
    $webClient = $null

    try {
        if ($null -eq $global:configData -or $null -eq $global:configData.Preferences) {
            $global:configData = Read-ConfigData
        }
        $pref = if ($null -ne $global:configData) { $global:configData.Preferences } else { $null }

        $enableAutoUpdate = if ($null -ne $pref -and $null -ne $pref.AutoUpdateEnabled) { [bool]$pref.AutoUpdateEnabled } else { $true }
        if (-not $enableAutoUpdate -and -not $Force) {
            Log-Message "[LIVEUPDATE] Auto-Update desativado nas preferencias locais."
            return
        }

        $updateUrl = if ($null -ne $pref -and -not [string]::IsNullOrWhiteSpace($pref.AutoUpdateUrl)) {
            $pref.AutoUpdateUrl
        } else {
            "https://raw.githubusercontent.com/digaooliveira96-debug/fibs-shield-updates/main/version.json"
        }
        if (-not $updateUrl.StartsWith("https://", [StringComparison]::OrdinalIgnoreCase)) {
            Log-Message "[LIVEUPDATE BLOQUEADO] URL de atualizacao sem HTTPS ($updateUrl)."
            return
        }

        $fibsStateFile = Join-Path $scriptDir "fibs_state.json"
        $fibsState = $null
        if (Test-Path $fibsStateFile) {
            $fibsState = Read-JsonStateSafe -Path $fibsStateFile
            if ($null -eq $fibsState) {
                $fibsState = (New-Object PSObject -Property @{ WelcomeEmailSent = $true; LastUpdateCheck = "" })
            }
        }
        if ($null -eq $fibsState) {
            $fibsState = (New-Object PSObject -Property @{ WelcomeEmailSent = $false; LastUpdateCheck = "" })
        }
        # Garante as propriedades esperadas mesmo em arquivos gravados por versoes antigas
        foreach ($prop in @("WelcomeEmailSent", "LastUpdateCheck", "LastUpdateAttemptVersion", "LastUpdateAttemptAt")) {
            if ($null -eq $fibsState.PSObject.Properties[$prop]) {
                $valor = if ($prop -eq "WelcomeEmailSent") { $false } else { "" }
                $fibsState | Add-Member -MemberType NoteProperty -Name $prop -Value $valor -Force
            }
        }

        $now = Get-Date
        $lastCheckTime = [DateTime]::MinValue
        if (-not [string]::IsNullOrWhiteSpace("$($fibsState.LastUpdateCheck)")) {
            [DateTime]::TryParse("$($fibsState.LastUpdateCheck)", [ref]$lastCheckTime) | Out-Null
        }

        # Verifica uma vez por dia, a partir de 1h da manha (antes da auditoria das 3:30h).
        # O servico roda a cada 2h. Na primeira execucao apos 01:00 que ainda nao verificou
        # hoje, busca a atualizacao. Garante versao atualizada antes da auditoria diaria.
        $jaVerificouHoje = ($lastCheckTime -gt [DateTime]::MinValue) -and ($lastCheckTime.Date -eq $now.Date)
        $dentroJanela    = $now.Hour -ge 1  # a partir de 1h da manha
        if (-not $Force -and -not $CheckUpdateOnly -and $jaVerificouHoje) {
            return
        }
        if (-not $Force -and -not $CheckUpdateOnly -and -not $dentroJanela) {
            return  # antes de 1h da manha: aguarda a janela diaria
        }

        # Chave publica obrigatoria: valida a assinatura RSA do manifesto
        $defaultPubKeyXml = '<RSAKeyValue><Modulus>xl4vygVDypOqBtFKnoazM8tDzvS/MubD4ZpMXt+WOFnhlZf3PHI75EEi+EMPqWK1w4MQeSGLbyk1O9uF9H+jC5UrOHZeWaHm8dL/1VR6gMyadIYDUyhf1EE+wNVA2sJptCtTnnMYFuj3YxNMshTJmC6fIzOaMHGup3G+/gZ22RhIYXB/DSRLq7rqIJ4aTlyCRPH1Vfs12q4aDM3XyvYIbb0Woms+zvieiB48mGbyWNOeXKeHnUDlgvoh83Kv2+NWA2qlix/RzNKKIR/bkTwXhGVF0ok5G7eATYGed38RkNsrlZg/KJc410iEhS++llTdTVCfkdWQG7FOnGlm8Ha1jSbBC/jTtAdsIu3+uQoByFoRoovTvnaWquWDTe5IZE/2/Y89D+kkBrI6CyMhLH20xpUcC+bTXLYQc/jgcSvEpuZRL1l0ypxm9oNh1xs8jFK82n38blszsXmiNQzWFJvW+sGXVT806ZkpFiZlrXHBfv4UWWzo+BWqY+MI3seZRK7h</Modulus><Exponent>AQAB</Exponent></RSAKeyValue>'
        $pubKeyFile = Join-Path $scriptDir "liveupdate_pubkey.xml"
        $pubKeyXml = $null
        if (Test-Path $pubKeyFile) {
            try { $pubKeyXml = [System.IO.File]::ReadAllText($pubKeyFile, [System.Text.Encoding]::UTF8) } catch {}
        }
        if ([string]::IsNullOrWhiteSpace($pubKeyXml)) {
            $pubKeyXml = $defaultPubKeyXml
            try {
                [System.IO.File]::WriteAllText($pubKeyFile, $defaultPubKeyXml, [System.Text.Encoding]::UTF8)
                Log-Message "[LIVEUPDATE] Chave publica oficial auto-restaurada em: $pubKeyFile"
            } catch {
                Log-Message "[LIVEUPDATE] Usando chave publica oficial embutida em memoria."
            }
        }

        Log-Message "[LIVEUPDATE] Verificando atualizacoes online no canal oficial GitHub..."

        # Garante suporte a TLS 1.2 para comunicacao segura com o GitHub
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor [System.Net.SecurityProtocolType]::Tls12
        } catch {}
        try {
            [System.Net.ServicePointManager]::SecurityProtocol = [System.Net.ServicePointManager]::SecurityProtocol -bor 3072
        } catch {}
        # Nunca herdar um "aceitar qualquer certificado" de outro trecho do processo
        [System.Net.ServicePointManager]::ServerCertificateValidationCallback = $null

        $webClient = New-Object System.Net.WebClient
        $webClient.Headers.Add("User-Agent", "MEC-Shield-LiveUpdate/$engineVersion")

        # Le manifesto remoto (version.json) com cache-buster para evitar retencao de CDN (Fastly 300s)
        $cacheBuster = [Environment]::TickCount
        $sep = if ($updateUrl.Contains("?")) { "&" } else { "?" }
        $manifestFetchUrl = "$updateUrl${sep}t=$cacheBuster"
        $manifestJson = $webClient.DownloadString($manifestFetchUrl)
        $manifest = $manifestJson | ConvertFrom-Json

        try {
            $fibsState.LastUpdateCheck = $now.ToString("yyyy-MM-dd HH:mm:ss")
            Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $fibsStateFile -Data $fibsState -Depth 5 }
        } catch {
            Log-Message "[LIVEUPDATE AVISO] Nao foi possivel gravar a data da verificacao: $_. A atualizacao continua."
        }

        if ($null -eq $manifest -or [string]::IsNullOrWhiteSpace($manifest.version)) {
            Log-Message "[LIVEUPDATE AVISO] Manifesto de versao invalido recebido do servidor."
            return
        }

        $remoteVer = [System.Version]$manifest.version
        $localVer = [System.Version]$engineVersion

        $localExe = Join-Path $scriptDir "MEC_Shield.exe"
        $exeVer = [System.Version]"0.0.0.0"
        if (Test-Path $localExe) {
            try {
                $fvi = (Get-Item $localExe).VersionInfo.FileVersion
                if (-not [string]::IsNullOrWhiteSpace($fvi)) { $exeVer = [System.Version]$fvi }
            } catch {}
        }

        $remoteVer3 = [System.Version]"$($remoteVer.Major).$($remoteVer.Minor).$([Math]::Max(0, $remoteVer.Build))"
        $exeVer3 = [System.Version]"$($exeVer.Major).$($exeVer.Minor).$([Math]::Max(0, $exeVer.Build))"
        $exeNeedsUpdate = ($exeVer.Major -eq 0) -or ($exeVer3 -lt $remoteVer3)
        $engineNeedsUpdate = ($remoteVer -gt $localVer)

        # -ForceUpdate so pula os prazos (24 h); a MESMA versao nunca e reinstalada. Antes o
        # botao do painel reinstalava sempre: o Setup fechava o painel e ninguem reabria.
        if (-not $engineNeedsUpdate -and -not $exeNeedsUpdate) {
            Log-Message "[LIVEUPDATE] FIBS esta 100% atualizado (Motor: v$engineVersion, Interface: v$exeVer). Nenhuma acao necessaria."
            return
        }

        # Pasta de desenvolvimento (tem a suite de testes): o Setup silencioso trocaria as
        # permissoes da pasta e registraria o servico nela (aconteceu em 30/09/2026).
        if (Test-Path (Join-Path $scriptDir "tests\MecShield.Tests.ps1")) {
            Log-Message "[LIVEUPDATE] Checagem de atualizacoes concluida sem alteracao no sistema: pasta de desenvolvimento ($scriptDir). Nada foi instalado."
            return
        }

        # Assinatura do manifesto: sem assinatura valida, nada e baixado.
        $payload = Get-LiveUpdatePayload -Manifest $manifest
        if (-not (Test-LiveUpdateSignature -PublicKeyXml $pubKeyXml -Payload $payload -SignatureBase64 "$($manifest.signature)")) {
            Log-Message "[LIVEUPDATE BLOQUEADO] O manifesto v$($manifest.version) NAO tem assinatura valida da MEC. Atualizacao recusada por seguranca."
            return
        }

        if (-not (Test-LiveUpdateAttemptAllowed -State $fibsState -RemoteVersion "$($manifest.version)" -Force:$Force)) {
            Log-Message "[LIVEUPDATE] A versao v$($manifest.version) ja foi aplicada/tentada nas ultimas 24h. Nova tentativa somente apos esse prazo."
            return
        }
        $fibsState.LastUpdateAttemptVersion = "$($manifest.version)"
        $fibsState.LastUpdateAttemptAt = (Get-Date).ToString("o")
        try { Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $fibsStateFile -Data $fibsState -Depth 5 } } catch {}

        $statusDesc = if ($engineNeedsUpdate) { "Motor: v$engineVersion -> v$($manifest.version)" } else { "Interface defasada: v$exeVer -> v$($manifest.version)" }
        Log-Message "[LIVEUPDATE] Atualizacao assinada detectada: v$($manifest.version) ($statusDesc). Baixando..."

        # Prepara pasta temporaria isolada
        $tempDir = Join-Path $scriptDir "temp"
        if (-not (Test-Path $tempDir)) { New-Item -ItemType Directory -Path $tempDir -Force | Out-Null }

        # 1) Instalador completo (Interface, Servico e Motor)
        $setupUrl = "$($manifest.setupUrl)"
        $setupSha = "$($manifest.setupSha256)".Trim().ToUpperInvariant()
        if (-not [string]::IsNullOrWhiteSpace($setupUrl) -and -not [string]::IsNullOrWhiteSpace($setupSha)) {
            $tempSetup = Join-Path $tempDir "MEC_Shield_Setup.exe"
            try {
                Log-Message "[LIVEUPDATE] Baixando instalador completo oficial v$($manifest.version)..."
                if (Test-Path $tempSetup) { Remove-Item $tempSetup -Force -ErrorAction SilentlyContinue }
                $webClient.DownloadFile($setupUrl, $tempSetup)
                $gotSha = Get-Sha256OfFile -Path $tempSetup
                if ($gotSha -ne $setupSha) {
                    Remove-Item $tempSetup -Force -ErrorAction SilentlyContinue
                    throw "SHA-256 do instalador baixado nao confere com o manifesto assinado."
                }
                Log-Message "[LIVEUPDATE] Instalador conferido (SHA-256 assinado). Executando em modo silencioso..."
                $script:LiveUpdateInstalou = $true
                $proc = Start-Process -FilePath $tempSetup -ArgumentList "/SP- /VERYSILENT /SUPPRESSMSGBOXES /NORESTART /DIR=`"$scriptDir`"" -PassThru
                $null = $proc.Handle
                if (-not $proc.WaitForExit(15 * 60 * 1000)) {
                    Log-Message "[LIVEUPDATE AVISO] O instalador passou de 15 minutos. Ele continua em segundo plano; esta rotina segue sem aguardar."
                    return
                }
                if ($proc.ExitCode -eq 0) {
                    Log-Message "[LIVEUPDATE 100% SUCESSO] Pacote completo v$($manifest.version) (Interface, Servico e Motor) instalado com sucesso!"
                    Remove-Item $tempSetup -Force -ErrorAction SilentlyContinue
                    return
                }
                Log-Message "[LIVEUPDATE AVISO] Instalador retornou codigo $($proc.ExitCode). Tentando atualizacao direta do motor..."
            } catch {
                Log-Message "[LIVEUPDATE AVISO] Falha no instalador completo: $_. Tentando atualizacao direta do motor..."
            }
        }

        # 2) Fallback: somente o motor (mesma exigencia de hash assinado)
        $downloadUrl = "$($manifest.downloadUrl)"
        $engineSha = "$($manifest.engineSha256)".Trim().ToUpperInvariant()
        if ([string]::IsNullOrWhiteSpace($downloadUrl) -or [string]::IsNullOrWhiteSpace($engineSha)) {
            Log-Message "[LIVEUPDATE] Manifesto sem motor avulso assinado. Nenhuma alteracao feita."
            return
        }

        $stageFile = Join-Path $tempDir "backup_engine_stage.ps1"
        if (Test-Path $stageFile) { Remove-Item $stageFile -Force -ErrorAction SilentlyContinue }
        $webClient.DownloadFile($downloadUrl, $stageFile)
        if ((Get-Sha256OfFile -Path $stageFile) -ne $engineSha) {
            Remove-Item $stageFile -Force -ErrorAction SilentlyContinue
            throw "SHA-256 do motor baixado nao confere com o manifesto assinado."
        }

        $stageContent = [System.IO.File]::ReadAllText($stageFile, [System.Text.Encoding]::UTF8)
        $parseErrors = $null
        $null = [System.Management.Automation.PSParser]::Tokenize($stageContent, [ref]$parseErrors)
        if ($null -ne $parseErrors -and $parseErrors.Count -gt 0) {
            throw "O arquivo baixado contem $($parseErrors.Count) erro(s) de sintaxe PowerShell. Abortando com seguranca."
        }

        # Backup garantido do script atual (.bak) e troca
        $liveEngineFile = Join-Path $scriptDir "backup_engine.ps1"
        $bakEngineFile = Join-Path $scriptDir "backup_engine.ps1.bak"
        Copy-Item $liveEngineFile $bakEngineFile -Force
        Move-Item $stageFile $liveEngineFile -Force
        $script:LiveUpdateInstalou = $true

        Log-Message "[LIVEUPDATE 100% SUCESSO] Motor FIBS atualizado com sucesso para a versao v$($manifest.version)!"
        Log-Message "[LIVEUPDATE] Backup da versao anterior salvo em: $bakEngineFile"

    } catch {
        Log-Message "[LIVEUPDATE] Checagem de atualizacoes concluida sem alteracao no sistema: $_"
    } finally {
        if ($null -ne $webClient) { $webClient.Dispose() }
    }
}

# ==============================================================================
# TRAVA DE EXECUCAO DO BACKUP (mutex do Windows + arquivo informativo p/ interface)
# ==============================================================================
$lockFile = Join-Path $scriptDir "backup_execution.lock"
$script:BackupMutex = $null
$script:BackupLockHeld = $false

# Devolve "Acquired", "Duplicate" (mesma tarefa ja rodando, disparo agendado) ou "Timeout".
function Enter-BackupLock {
    param([string]$TaskName, [switch]$Manual, [int]$MaxWaitSec = 300)
    if ($null -eq $script:BackupMutex) { $script:BackupMutex = New-MecNamedMutex -Name "Backup" }
    $waited = 0
    while ($true) {
        if (Enter-MecMutex -Mutex $script:BackupMutex -TimeoutMs 0) {
            $script:BackupLockHeld = $true
            try { Write-TextFileAtomic -Path $lockFile -Content "$TaskName | PID:$PID | $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" } catch {}
            return "Acquired"
        }
        $owner = ""
        try { if (Test-Path $lockFile) { $owner = "$([System.IO.File]::ReadAllText($lockFile, [System.Text.Encoding]::UTF8))".Trim() } } catch {}
        $ownerTask = ""
        if ($owner -match '^(.*?)\s*\|\s*PID:(\d+)') { $ownerTask = $matches[1].Trim() }
        if (-not $Manual -and $ownerTask -eq $TaskName) { return "Duplicate" }
        if ($waited -ge $MaxWaitSec) { return "Timeout" }
        Log-Message "Aviso: Outra tarefa de backup em andamento ($owner). Aguardando liberacao ($waited/$MaxWaitSec s)..."
        if (Enter-MecMutex -Mutex $script:BackupMutex -TimeoutMs 5000) {
            $script:BackupLockHeld = $true
            try { Write-TextFileAtomic -Path $lockFile -Content "$TaskName | PID:$PID | $(Get-Date -Format 'yyyy-MM-dd HH:mm:ss')" } catch {}
            return "Acquired"
        }
        $waited += 5
    }
}

function Exit-BackupLock {
    if (-not $script:BackupLockHeld) { return }
    try { Remove-Item $lockFile -Force -ErrorAction SilentlyContinue } catch {}
    Exit-MecMutex $script:BackupMutex
    $script:BackupLockHeld = $false
}

function Get-DriveFreeMB {
    param([string]$Path)
    try {
        $r = [System.IO.Path]::GetPathRoot($Path)
        $d = New-Object System.IO.DriveInfo($r)
        return [math]::Round($d.AvailableFreeSpace / 1MB, 2)
    } catch { return 0 }
}

# ------------------------------------------------------------------------------
# PROTECAO DE DISCO
# O disco do banco precisa de folga para o Firebird crescer o .FDB e gravar arquivos
# de ordenacao; se ele zerar, o Sismotel para. Toda gravacao do MEC Shield nesse disco
# (copia, temporario do gbak, sandbox da auditoria, fail-safe) deixa essa folga livre.
# Reserva minima de 5 GB em QUALQUER disco (decisao do usuario): com menos que isso o
# servidor do cliente ja comeca a travar. Antes era 512 MB fora do disco do banco.
# ------------------------------------------------------------------------------
# No disco do banco a reserva e fixa em 8 GB (decisao do usuario, 30/09/2026): os 10%
# anteriores exigiam 24 GB livres num disco de 240 GB e barravam clientes com HD pequeno.
$script:MinFreeDiskMB = 5120
$script:MinFreeDbDiskMB = 8192
function Get-DiskReserveMB {
    param([double]$TotalMB, [bool]$IsDbDrive)
    if ($IsDbDrive) { return $script:MinFreeDbDiskMB }
    return $script:MinFreeDiskMB
}

# Espaco para processar o banco num disco: Factor x banco (no minimo MinMB) mais a
# reserva do disco (5 GB; no disco do banco, 8 GB).
function Get-RequiredFreeMB {
    param([double]$DbSizeMB, [double]$Factor, [double]$MinMB = 0, [double]$DriveTotalMB = 0, [bool]$IsDbDrive = $false)
    $base = [Math]::Max($MinMB, $DbSizeMB * $Factor)
    $reserve = Get-DiskReserveMB -TotalMB $DriveTotalMB -IsDbDrive $IsDbDrive
    return [math]::Round($base + $reserve, 0)
}

function Get-DriveSpaceInfo {
    param([string]$Path)
    try {
        $d = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($Path))
        if (-not $d.IsReady) { return $null }
        return (New-Object PSObject -Property @{ FreeMB = $d.AvailableFreeSpace / 1MB; TotalMB = $d.TotalSize / 1MB })
    } catch { return $null }
}

# Espaco exigido num disco para os temporarios (Factor 1.5: FBK + GZ) ou para a sandbox
# da auditoria (Factor 2.5: FBK extraido + FDB restaurado), com a folga do disco do banco.
function Get-ProcessingRequiredMB {
    param([string]$Path, [string]$DbDrive, [double]$DbSizeMB, [double]$Factor, [double]$MinMB = 0)
    $root = [System.IO.Path]::GetPathRoot($Path)
    $info = Get-DriveSpaceInfo -Path $root
    $total = if ($null -ne $info) { $info.TotalMB } else { 0 }
    return Get-RequiredFreeMB -DbSizeMB $DbSizeMB -Factor $Factor -MinMB $MinMB -DriveTotalMB $total -IsDbDrive ($root -eq $DbDrive)
}

# Abre espaco para a nova copia ANTES de gravar num destino local: remove os backups
# mais antigos do prefixo (sempre preservando os MinKeep mais recentes) ate sobrar
# copia + folga. Se nem assim couber, a copia NAO e gravada. O "expurgo preventivo"
# anterior so reaplicava a retencao normal, que ja tinha rodado: nao liberava nada.
function Invoke-DestinationSpaceGuard {
    param(
        [string]$Directory,
        [string]$Prefix,
        [double]$IncomingMB,
        [bool]$IsDbDrive,
        [int]$MinKeep = 3,
        [scriptblock]$SpaceProvider = { param($p) Get-DriveSpaceInfo -Path $p }
    )
    $info = & $SpaceProvider $Directory
    if ($null -eq $info) {
        return (New-Object PSObject -Property @{ Ok = $true; Removed = 0; FreeMB = -1; RequiredMB = 0; Message = "Espaco livre nao informado pelo Windows; copia segue." })
    }
    $isGDrive = (-not $IsDbDrive) -and ($Directory -notmatch '^(?i)C:\\Users\\[^\\]+\\(My Drive|Meu Drive|Mi unidad|Mon Drive|Meine Ablage|Il mio Drive)(\\|$)') -and (Test-IsGoogleDrivePath -Path $Directory)
    $reserveMB = if ($isGDrive) { 512 } else { Get-DiskReserveMB -TotalMB $info.TotalMB -IsDbDrive $IsDbDrive }
    $minStopMB = if ($isGDrive) { [math]::Round($IncomingMB + 100, 0) } else { [math]::Round($IncomingMB + $reserveMB, 0) }
    $required = [math]::Round($IncomingMB + $reserveMB, 0)
    $initialFreeMB = [double]$info.FreeMB
    $freedMB = [double]0
    $removed = 0
    if ($info.FreeMB -lt $required) {
        $antigos = @(Get-PrefixBackupFiles -Directory $Directory -Prefix $Prefix | Select-Object -Skip ([Math]::Max(0, $MinKeep)))
        [array]::Reverse($antigos)   # do mais antigo para o mais recente
        foreach ($f in $antigos) {
            $effectiveFree = if ($isGDrive) { [Math]::Max([double]$info.FreeMB, ($initialFreeMB + $freedMB)) } else { [double]$info.FreeMB }
            if ($effectiveFree -ge $required) { break }
            try {
                $fMB = [double]($f.Length / 1MB)
                Remove-Item $f.FullName -Force -ErrorAction Stop
                $removed++
                $freedMB += $fMB
                Log-Message "PROTECAO DE DISCO: backup antigo removido para liberar espaco: $($f.Name) ($([math]::Round($fMB, 2)) MB)"
            } catch {
                Log-Message "PROTECAO DE DISCO: nao foi possivel remover $($f.Name): $_"
            }
            $info = & $SpaceProvider $Directory
            if ($null -eq $info) { break }
        }
    }
    if ($null -eq $info) {
        return (New-Object PSObject -Property @{ Ok = $true; Removed = $removed; FreeMB = -1; RequiredMB = $required; Message = "Espaco livre nao informado pelo Windows; copia segue." })
    }
    $finalFree = if ($isGDrive) { [Math]::Max([double]$info.FreeMB, ($initialFreeMB + $freedMB)) } else { [double]$info.FreeMB }
    $free = [math]::Round($finalFree, 0)
    if ($finalFree -ge $minStopMB) {
        return (New-Object PSObject -Property @{ Ok = $true; Removed = $removed; FreeMB = $free; RequiredMB = $minStopMB; Message = "Espaco OK ($free MB livres, exigido $minStopMB MB)." })
    }
    $folga = if ($IsDbDrive) { "folga do disco do banco" } else { "folga minima" }
    return (New-Object PSObject -Property @{ Ok = $false; Removed = $removed; FreeMB = $free; RequiredMB = $minStopMB; Message = "Espaco insuficiente em '$Directory': $free MB livres, exigido $minStopMB MB (copia de $([math]::Round($IncomingMB, 0)) MB + $folga). Copia nao gravada para proteger o disco." })
}

# Remove sobras de rotinas interrompidas (FBK/GZ parciais) das pastas temporarias
# exclusivas do MEC Shield. So e chamada com a trava de backup em maos.
# Cria a pasta (se preciso) e prova que da para gravar nela. Erro de New-Item e
# nao-terminante: sem -ErrorAction Stop o try/catch nao via a falha e o motor seguia
# com uma pasta que nem existia (SRVILHA 29/09/2026: D:\FIBS_TEMP nunca foi criada e o
# gbak falhou 3x com "cannot open status and error output file").
function Test-WritableDirectory {
    param([string]$Path, [switch]$Hide)
    try {
        if (-not (Test-Path -LiteralPath $Path -PathType Container)) {
            New-Item -ItemType Directory -Path $Path -Force -ErrorAction Stop | Out-Null
        }
        $probe = Join-Path $Path ("mec_probe_{0}.tmp" -f $PID)
        [System.IO.File]::WriteAllText($probe, "ok")
        Remove-Item -LiteralPath $probe -Force -ErrorAction SilentlyContinue
    } catch {
        Log-Message "Aviso: a pasta '$Path' nao aceita gravacao ($($_.Exception.Message)). Tentando a proxima opcao."
        return $false
    }
    if ($Hide) {
        try {
            $attr = [System.IO.File]::GetAttributes($Path)
            if (($attr -band [System.IO.FileAttributes]::Hidden) -ne [System.IO.FileAttributes]::Hidden) {
                [System.IO.File]::SetAttributes($Path, $attr -bor [System.IO.FileAttributes]::Hidden)
            }
        } catch {}
    }
    return $true
}

function Clear-StaleBackupTemp {
    param([string[]]$Directories)
    foreach ($dir in ($Directories | Select-Object -Unique)) {
        if ([string]::IsNullOrWhiteSpace($dir) -or -not (Test-Path $dir)) { continue }
        $leaf = Split-Path $dir -Leaf
        if ($leaf -ne "FIBS_TEMP" -and $leaf -ne "temp_backup") { continue }
        Get-ChildItem -Path $dir -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer -and ($_.Name -match '\.(fbk|GZ)$' -or $_.Name -match '^gbak_.*_log\.txt$') } | ForEach-Object {
            Log-Message "Limpeza: removendo sobra de rotina interrompida: $($_.FullName) ($([math]::Round($_.Length / 1MB, 2)) MB)"
            Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue
        }
    }
}

# ------------------------------------------------------------------------------
# SAUDE DO ARMAZENAMENTO (v2.2.60)
# SRVCC 11/10/2026: o mesmo .fbk lido duas vezes deu dois SHA-256 diferentes. Os
# compactadores nao tinham culpa (o 7-Zip abriu os dois GZ sem erro de CRC): o SSD
# registrava o evento 153 (I/O repetido) no fim do E: e o HD USB tinha 1400 setores
# pendentes. Estas funcoes dizem em que disco fisico fica uma pasta, se o SMART do
# Windows preve falha e quantos erros de disco o Windows registrou, para o e-mail
# apontar a causa ao tecnico. So WMI e Get-WinEvent (Windows 7 / PS 2+), sempre em
# try: diagnostico nunca derruba o backup.
# ------------------------------------------------------------------------------
# Executa um bloco PowerShell em runspace separado com limite de tempo (evita que
# consultas WMI/SMART travem o motor quando um pendrive/disco USB queimado trava o driver).
function Invoke-MecScriptWithTimeout {
    param([string]$ScriptText, [int]$TimeoutMs = 5000)
    if ([string]::IsNullOrWhiteSpace($ScriptText)) { return @() }
    $ps = $null
    try {
        $ps = [System.Management.Automation.PowerShell]::Create()
        [void]$ps.AddScript($ScriptText)
        $iar = $ps.BeginInvoke()
        if ($iar.AsyncWaitHandle.WaitOne($TimeoutMs, $false)) {
            $res = $ps.EndInvoke($iar)
            try { $ps.Dispose() } catch {}
            if ($null -eq $res) { return @() }
            return $res
        }
        try { [void]$ps.BeginStop($null, $null) } catch {}
        Log-Message "AVISO: consulta de hardware excedeu ${TimeoutMs}ms (possivel disco/USB travado); prosseguindo sem bloquear."
        return @()
    } catch {
        if ($null -ne $ps) { try { $ps.Dispose() } catch {} }
        return @()
    }
}

function Get-PhysicalDiskOfPath {
    param([string]$Path)
    try {
        if ([string]::IsNullOrWhiteSpace($Path)) { return $null }
        $root = [System.IO.Path]::GetPathRoot($Path)
        if ([string]::IsNullOrWhiteSpace($root) -or $root.StartsWith("\") -or $root.Length -lt 2) { return $null }
        $letter = $root.Substring(0, 2).ToUpper()
        if ($letter -notmatch '^[A-Z]:$') { return $null }
        $wmiScript = @'
Get-WmiObject -Query "ASSOCIATORS OF {Win32_LogicalDisk.DeviceID='__LETTER__'} WHERE AssocClass=Win32_LogicalDiskToPartition" -ErrorAction Stop | ForEach-Object {
    $partId = "$($_.DeviceID)".Replace("'", "''")
    Get-WmiObject -Query "ASSOCIATORS OF {Win32_DiskPartition.DeviceID='$partId'} WHERE AssocClass=Win32_DiskDriveToDiskPartition" -ErrorAction Stop
} | ForEach-Object {
    $sz = if ($null -ne $_.Size) { [long]$_.Size } else { [long]0 }
    New-Object PSObject -Property @{
        Index     = [int]$_.Index
        Model     = "$($_.Model)".Trim()
        Interface = "$($_.InterfaceType)"
        Status    = "$($_.Status)"
        PnpId     = "$($_.PNPDeviceID)"
        Size      = $sz
    }
}
'@.Replace("__LETTER__", $letter)
        $drives = @(Invoke-MecScriptWithTimeout -ScriptText $wmiScript -TimeoutMs 5000)
        foreach ($d in $drives) {
            if ($null -eq $d -or $d -is [System.Array]) { continue }
            if ([string]::IsNullOrWhiteSpace("$($d.Model)") -and [string]::IsNullOrWhiteSpace("$($d.PnpId)")) { continue }
            if ([long]$d.Size -le 0 -and "$($d.Interface)" -eq "USB") { continue }
            return (New-Object PSObject -Property @{
                Index     = [int]$d.Index
                Model     = "$($d.Model)".Trim()
                Interface = "$($d.Interface)"
                Status    = "$($d.Status)"
                PnpId     = "$($d.PnpId)"
                Letter    = $letter
            })
        }
    } catch {}
    return $null
}

# InstanceName (PNPDeviceID + "_0") -> PredictFailure. Disco USB costuma nao responder.
function Get-SmartPredictFailureMap {
    $map = @{}
    try {
        $smartScript = @'
Get-WmiObject -Namespace "root\wmi" -Class MSStorageDriver_FailurePredictStatus -ErrorAction Stop | ForEach-Object {
    New-Object PSObject -Property @{
        InstanceName   = "$($_.InstanceName)"
        PredictFailure = [bool]$_.PredictFailure
    }
}
'@
        $st = @(Invoke-MecScriptWithTimeout -ScriptText $smartScript -TimeoutMs 5000)
        foreach ($s in $st) {
            if ($null -eq $s -or [string]::IsNullOrWhiteSpace("$($s.InstanceName)")) { continue }
            $map["$($s.InstanceName)".ToUpper()] = [bool]$s.PredictFailure
        }
    } catch {}
    return $map
}

# $true = SMART preve falha | $false = SMART ok | $null = sem leitura
function Test-SmartPredictFailure {
    param($Disk, [hashtable]$Map)
    if ($null -eq $Disk -or $null -eq $Map -or [string]::IsNullOrWhiteSpace($Disk.PnpId)) { return $null }
    $pnp = $Disk.PnpId.ToUpper()
    foreach ($k in $Map.Keys) {
        if ($k.StartsWith($pnp)) { return [bool]$Map[$k] }
    }
    return $null
}

function Get-DiskEventMeaning {
    param([string]$Provider, [int]$Id)
    if ($Provider -match "WHEA") { return "erro de HARDWARE (memoria RAM, CPU ou barramento)" }
    if ($Provider -match "Ntfs") { return "sistema de arquivos (NTFS) com erro" }
    switch ($Id) {
        7   { return "SETOR DEFEITUOSO no disco" }
        11  { return "erro de controladora/cabo do disco" }
        15  { return "disco nao respondeu (nao pronto)" }
        51  { return "erro de leitura/gravacao em disco (paginacao)" }
        52  { return "SMART preve FALHA do disco" }
        153 { return "leitura/gravacao precisou ser repetida (disco lento ou falhando)" }
        154 { return "falha de hardware de I/O no disco" }
    }
    return "evento de disco"
}

# Erros de disco/NTFS/WHEA no log do Sistema dos ultimos $Days dias, agrupados.
function Get-DiskErrorEventSummary {
    param([int]$Days = 7)
    $res = @()
    $inicio = (Get-Date).AddDays(-$Days)
    $fontes = @(
        @{ P = "disk"; Ids = @(7, 11, 15, 51, 52, 153, 154) },
        @{ P = "Ntfs"; Ids = @(55, 98, 137, 140) },
        @{ P = "Microsoft-Windows-Ntfs"; Ids = @(55, 98, 137, 140) },
        @{ P = "Microsoft-Windows-WHEA-Logger"; Ids = @() }
    )
    foreach ($f in $fontes) {
        try {
            $filtro = @{ LogName = "System"; ProviderName = $f.P; Level = @(1, 2, 3); StartTime = $inicio }
            if ($f.Ids.Count -gt 0) { $filtro.Id = $f.Ids }
            $ev = @(Get-WinEvent -FilterHashtable $filtro -MaxEvents 500 -ErrorAction Stop)
            foreach ($g in @($ev | Group-Object Id)) {
                $discos = @()
                foreach ($e in @($g.Group)) {
                    if ("$($e.Message)" -match '(?i)(?:Harddisk|Disk|Disco)\s*#?\s*(\d+)') {
                        if ($discos -notcontains $matches[1]) { $discos += $matches[1] }
                    }
                }
                $ultimo = ($g.Group | Sort-Object TimeCreated -Descending | Select-Object -First 1).TimeCreated
                $res += (New-Object PSObject -Property @{ Provider = $f.P; Id = [int]$g.Name; Count = $g.Count; Disks = $discos; Last = $ultimo })
            }
        } catch {}
    }
    return $res
}

# ------------------------------------------------------------------------------
# CRYSTALDISKINFO (v2.2.79)
# 21/11/2026: 13 e-mails de 3 clientes, so 1 real. O alerta preventivo disparava
# por eventos do Windows (ex.: Ntfs 55 x91 de um HD desativado/externo) com o SMART
# ok. Agora quem decide e o CrystalDiskInfo (MIT, pasta CrystalDiskInfo\ ao lado do
# motor): le o S.M.A.R.T. de verdade (setores realocados/pendentes, vida do SSD) e
# da o mesmo veredito que o tecnico ve na tela: Good / Caution / Bad.
# Sem leitura (pasta ausente, disco em RAID/USB sem SMART) = regra antiga.
# ------------------------------------------------------------------------------
function ConvertFrom-CrystalDiskInfoText {
    param([string]$Text)
    $disks = @()
    if ([string]::IsNullOrWhiteSpace($Text)) { return $disks }
    $cur = $null
    $modo = ""
    foreach ($raw in ($Text -split "`r?`n")) {
        $line = "$raw"
        if ($line -match '^\s*Model\s*:\s*(.+?)\s*$') {
            if ($null -ne $cur) { $disks += $cur }
            $cur = New-Object PSObject -Property @{
                Model = $matches[1]; Serial = ""; Interface = ""; SizeText = ""; Letters = @()
                Health = "Unknown"; HealthPct = -1; TemperatureC = -1; PowerOnHours = -1
                Reallocated = [long]-1; Pending = [long]-1; Uncorrectable = [long]-1; MediaErrors = [long]-1
            }
            $modo = ""
            continue
        }
        if ($null -eq $cur) { continue }
        if ($line -match '^\s*Serial Number\s*:\s*(.+?)\s*$') { $cur.Serial = $matches[1]; continue }
        if ($line -match '^\s*Interface\s*:\s*(.+?)\s*$') { $cur.Interface = $matches[1]; continue }
        if ($line -match '^\s*Disk Size\s*:\s*(.+?)\s*$') { $cur.SizeText = $matches[1]; continue }
        if ($line -match '^\s*Health Status\s*:\s*(.+?)\s*$') {
            $h = $matches[1]
            if ($h -match '(?i)^Good') { $cur.Health = "Good" }
            elseif ($h -match '(?i)^Caution') { $cur.Health = "Caution" }
            elseif ($h -match '(?i)^Bad') { $cur.Health = "Bad" }
            else { $cur.Health = "Unknown" }
            if ($h -match '\((\d+)\s*%\)') { $cur.HealthPct = [int]$matches[1] }
            continue
        }
        if ($line -match '^\s*Temperature\s*:\s*(\d+)\s*C') { $cur.TemperatureC = [int]$matches[1]; continue }
        if ($line -match '^\s*Power On Hours\s*:\s*(\d+)') { $cur.PowerOnHours = [int]$matches[1]; continue }
        if ($line -match '^\s*Drive Letter\s*:\s*(.*)$') {
            $ls = @()
            foreach ($m in [regex]::Matches($matches[1], '[A-Za-z]:')) { $ls += $m.Value.ToUpper() }
            $cur.Letters = $ls
            continue
        }
        if ($line -match '^ID\s+Cur\s+Wor\s+Thr') { $modo = "ATA"; continue }
        if ($line -match '^ID\s+RawValues') { $modo = "NVME"; continue }
        if ($line -match '^--') { $modo = ""; continue }
        if ($modo -eq "ATA" -and $line -match '^([0-9A-Fa-f]{2})\s+\S+\s+\S+\s+\S+\s+([0-9A-Fa-f]{12})\s') {
            $id = $matches[1].ToUpper()
            $val = [Convert]::ToInt64($matches[2], 16)
            if ($id -eq "05") { $cur.Reallocated = $val }
            elseif ($id -eq "C5") { $cur.Pending = $val }
            elseif ($id -eq "C6") { $cur.Uncorrectable = $val }
            continue
        }
        if ($modo -eq "NVME" -and $line -match '^([0-9A-Fa-f]{2})\s+([0-9A-Fa-f]{12})\s') {
            if ($matches[1].ToUpper() -eq "0E") { $cur.MediaErrors = [Convert]::ToInt64($matches[2], 16) }
            continue
        }
    }
    if ($null -ne $cur) { $disks += $cur }
    return $disks
}

# Roda o CrystalDiskInfo (/CopyExit gera DiskInfo.txt) e devolve os discos lidos, ou
# $null sem leitura (motivo em $script:CdiLastError). Reaproveita a leitura feita ha
# menos de $MaxAgeMinutes. Precisa de administrador (o servico roda como SYSTEM):
# sem isso devolve $null na hora, sem abrir UAC. Travou = processo encerrado.
function Get-CrystalDiskInfoReport {
    param([int]$MaxAgeMinutes = 60, [int]$TimeoutSeconds = 90, [string]$Dir = "")
    $script:CdiLastError = ""
    try {
        if ([string]::IsNullOrWhiteSpace($Dir)) {
            $base = Get-Variable -Name scriptDir -ValueOnly -ErrorAction SilentlyContinue
            if ([string]::IsNullOrWhiteSpace("$base")) { $script:CdiLastError = "pasta do motor desconhecida"; return $null }
            $Dir = Join-Path "$base" "CrystalDiskInfo"
        }
        $exe64 = Join-Path $Dir "DiskInfo64.exe"
        $exe32 = Join-Path $Dir "DiskInfo32.exe"
        $os64 = ([IntPtr]::Size -eq 8) -or (-not [string]::IsNullOrEmpty($env:PROCESSOR_ARCHITEW6432))
        $exe = $null
        if ($os64 -and (Test-Path $exe64)) { $exe = $exe64 } elseif (Test-Path $exe32) { $exe = $exe32 }
        if ($null -eq $exe) { $script:CdiLastError = "CrystalDiskInfo nao encontrado em $Dir"; return $null }
        $txt = Join-Path $Dir "DiskInfo.txt"
        if ($MaxAgeMinutes -gt 0 -and (Test-Path $txt)) {
            $idade = ((Get-Date) - (Get-Item $txt).LastWriteTime).TotalMinutes
            if ($idade -ge 0 -and $idade -lt $MaxAgeMinutes) {
                $cache = @(ConvertFrom-CrystalDiskInfoText -Text ([System.IO.File]::ReadAllText($txt)) | Where-Object { $null -ne $_ })
                if ($cache.Count -gt 0) { return $cache }
            }
        }
        $isAdmin = $false
        try { $isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator) } catch {}
        if (-not $isAdmin) { $script:CdiLastError = "sem privilegio de administrador"; return $null }
        # Idioma fixo em ingles: o texto (Good/Caution/Bad) nao muda com o Windows do cliente.
        try { [System.IO.File]::WriteAllText((Join-Path $Dir "DiskInfo.ini"), "[Setting]`r`nLanguage=English`r`n") } catch {}
        if (Test-Path $txt) { Remove-Item $txt -Force -ErrorAction SilentlyContinue }
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = "/CopyExit"
        $psi.WorkingDirectory = $Dir
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $proc = [System.Diagnostics.Process]::Start($psi)
        try { $proc.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
        if (-not $proc.WaitForExit($TimeoutSeconds * 1000)) {
            try { $proc.Kill() } catch {}
            $script:CdiLastError = "CrystalDiskInfo nao respondeu em $TimeoutSeconds s (processo encerrado)"
            Log-Message "AVISO: $($script:CdiLastError)."
            return $null
        }
        if (-not (Test-Path $txt)) { $script:CdiLastError = "CrystalDiskInfo terminou sem gerar DiskInfo.txt"; return $null }
        $lidos = @(ConvertFrom-CrystalDiskInfoText -Text ([System.IO.File]::ReadAllText($txt)) | Where-Object { $null -ne $_ })
        if ($lidos.Count -eq 0) { $script:CdiLastError = "nenhum disco lido pelo CrystalDiskInfo"; return $null }
        return $lidos
    } catch {
        $script:CdiLastError = "$($_.Exception.Message)"
        return $null
    }
}

function Find-CrystalDiskForLetter {
    param($Disks, [string]$Letter)
    if ([string]::IsNullOrWhiteSpace($Letter) -or $Letter.Length -lt 2) { return $null }
    $alvo = $Letter.Substring(0, 2).ToUpper()
    foreach ($c in @($Disks)) {
        if ($null -ne $c -and @($c.Letters) -contains $alvo) { return $c }
    }
    return $null
}

function Format-CrystalDiskLine {
    param($Disk)
    if ($null -eq $Disk) { return "" }
    $saude = "DESCONHECIDO"
    if ("$($Disk.Health)" -eq "Good") { $saude = "BOM" }
    elseif ("$($Disk.Health)" -eq "Caution") { $saude = "ATENCAO" }
    elseif ("$($Disk.Health)" -eq "Bad") { $saude = "RUIM" }
    $t = "$($Disk.Model)"
    if (@($Disk.Letters).Count -gt 0) { $t += " [$(@($Disk.Letters) -join ' ')]" }
    $t += ": $saude"
    if ([int]$Disk.HealthPct -ge 0) { $t += " ($($Disk.HealthPct)%)" }
    if ([int]$Disk.TemperatureC -ge 0) { $t += " | $($Disk.TemperatureC) C" }
    if ([long]$Disk.Reallocated -ge 0) { $t += " | realocados $($Disk.Reallocated)" }
    if ([long]$Disk.Pending -ge 0) { $t += " | pendentes $($Disk.Pending)" }
    if ([long]$Disk.Uncorrectable -ge 0) { $t += " | incorrigiveis $($Disk.Uncorrectable)" }
    if ([long]$Disk.MediaErrors -ge 0) { $t += " | erros de midia $($Disk.MediaErrors)" }
    return $t
}

# Setores com defeito (realocados + pendentes + incorrigiveis + erros de midia NVMe).
# -1 = o disco nao informa esses contadores.
function Get-CrystalBadSectorCount {
    param($Disk)
    if ($null -eq $Disk) { return [long]-1 }
    $soma = [long]0
    $temAlgum = $false
    foreach ($v in @([long]$Disk.Reallocated, [long]$Disk.Pending, [long]$Disk.Uncorrectable, [long]$Disk.MediaErrors)) {
        if ($v -ge 0) { $soma += $v; $temAlgum = $true }
    }
    if (-not $temAlgum) { return [long]-1 }
    return $soma
}

# ATENCAO do CrystalDiskInfo que merece e-mail (sinal forte): setor pendente ou
# incorrigivel, erro de midia (NVMe), 50+ setores realocados, ou disco que nao informa
# contadores (ex.: NVMe com pouca reserva/vida - ai o proprio veredito ja e forte).
function Test-CrystalCautionIsSerious {
    param($Disk)
    if ($null -eq $Disk) { return $false }
    if ([long]$Disk.Pending -gt 0 -or [long]$Disk.Uncorrectable -gt 0 -or [long]$Disk.MediaErrors -gt 0) { return $true }
    if ([long]$Disk.Reallocated -ge 50) { return $true }
    if ((Get-CrystalBadSectorCount -Disk $Disk) -lt 0) { return $true }
    return $false
}

# Cartoes coloridos (HTML de e-mail, so tabelas: abre igual no Outlook, Gmail e celular)
# com a saude de cada disco no estilo do CrystalDiskInfo. $DbPath/$Destinations dizem o
# que cada disco guarda (banco do Sismotel / backup).
function Get-DiskHealthCardsHtml {
    param($Disks, [string]$DbPath = "", [string[]]$Destinations = @())
    $html = ""
    $dbLetra = ""
    try { if (-not [string]::IsNullOrWhiteSpace($DbPath) -and -not $DbPath.StartsWith("\")) { $dbLetra = $DbPath.Substring(0, 2).ToUpper() } } catch {}
    $destLetras = @()
    foreach ($d in @($Destinations)) {
        try { if (-not [string]::IsNullOrWhiteSpace($d) -and -not $d.StartsWith("\") -and $d.Length -ge 2) { $destLetras += $d.Substring(0, 2).ToUpper() } } catch {}
    }
    # Pior disco primeiro: o tecnico ve logo o que importa.
    $ordem = @{ "Bad" = 0; "Caution" = 1; "Unknown" = 2; "Good" = 3 }
    $lista = @(@($Disks) | Where-Object { $null -ne $_ } | Sort-Object { $o = $ordem["$($_.Health)"]; if ($null -eq $o) { 2 } else { $o } })
    foreach ($c in $lista) {
        $h = "$($c.Health)"
        $cor = "#475569"; $icone = "&#63;"; $rotulo = "SEM LEITURA"
        $explica = "O programa n&atilde;o conseguiu ler a sa&uacute;de deste disco (comum em HD externo ou RAID)."
        if ($h -eq "Good") {
            $cor = "#16a34a"; $icone = "&#10004;"; $rotulo = "SAUD&Aacute;VEL"
            $explica = "Disco em bom estado. Nada a fazer."
        } elseif ($h -eq "Caution") {
            $cor = "#d97706"; $icone = "&#9888;"; $rotulo = "ATEN&Ccedil;&Atilde;O"
            $explica = "O disco come&ccedil;ou a ter setores com defeito. Ainda funciona, mas tende a piorar: programe a troca."
        } elseif ($h -eq "Bad") {
            $cor = "#dc2626"; $icone = "&#10006;"; $rotulo = "CR&Iacute;TICO"
            $explica = "O disco est&aacute; falhando e pode parar a qualquer momento. Troque o quanto antes."
        }
        $pctTxt = if ([int]$c.HealthPct -ge 0) { "<div style='font-size:13px; margin-top:2px;'>$([int]$c.HealthPct) %</div>" } else { "" }
        $letras = @($c.Letters)
        $titulo = if ($letras.Count -gt 0) { "Disco $($letras -join ' ')" } else { "Disco sem letra" }
        $papeis = @()
        foreach ($l in $letras) {
            if ($dbLetra -and $l -eq $dbLetra -and $papeis -notcontains "banco do Sismotel") { $papeis += "banco do Sismotel" }
            if ($destLetras -contains $l -and $papeis -notcontains "backup") { $papeis += "backup" }
        }
        if ($papeis.Count -gt 0) { $titulo += " &nbsp;<span style='font-size:12px; color:#93c5fd; font-weight:700;'>(guarda: $($papeis -join ' e '))</span>" }
        $linhas = @()
        if ([int]$c.TemperatureC -ge 0) {
            $tq = if ([int]$c.TemperatureC -ge 55) { "<span style='color:#f87171;'>alta</span>" } else { "normal" }
            $linhas += "Temperatura: <strong>$([int]$c.TemperatureC) &deg;C</strong> ($tq)"
        }
        $ruins = Get-CrystalBadSectorCount -Disk $c
        if ($ruins -ge 0) {
            $rq = if ($ruins -eq 0) { "<span style='color:#4ade80;'>&oacute;timo</span>" } else { "<span style='color:#fbbf24;'>quanto mais sobe, pior</span>" }
            $linhas += "Setores com defeito: <strong>$ruins</strong> ($rq)"
        }
        if ([int]$c.PowerOnHours -ge 0) { $linhas += "Tempo ligado: $([math]::Round([int]$c.PowerOnHours / 24 / 365, 1)) anos ($([int]$c.PowerOnHours) h)" }
        $modelo = ConvertTo-HtmlSafe "$($c.Model)"
        $html += @"
<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='margin:0 0 10px 0; border:1px solid #334155; border-radius:8px; background-color:#0f172a;'>
  <tr>
    <td width='118' align='center' valign='middle' bgcolor='$cor' style='background-color:$cor; color:#ffffff; padding:14px 6px; border-radius:7px 0 0 7px;'>
      <div style='font-size:30px; line-height:1;'>$icone</div>
      <div style='font-size:14px; font-weight:800; margin-top:6px; letter-spacing:0.4px;'>$rotulo</div>
      $pctTxt
    </td>
    <td valign='top' style='padding:12px 16px; color:#e2e8f0; font-size:14px; line-height:1.55;'>
      <div style='font-weight:800; font-size:15px; color:#ffffff;'>$titulo</div>
      <div style='font-size:12px; color:#94a3b8; margin-bottom:6px;'>$modelo</div>
      <div>$($linhas -join '<br/>')</div>
      <div style='margin-top:6px; color:#cbd5e1;'>$explica</div>
    </td>
  </tr>
</table>
"@
    }
    return $html
}

# Historico diario da saude dos discos (para acompanhar a evolucao):
# logs\saude_discos.log, uma linha por disco a cada auditoria. Guarda ~2 anos.
function Write-DiskHealthHistory {
    param($Disks, [string]$Path = "")
    try {
        $lista = @(@($Disks) | Where-Object { $null -ne $_ })
        if ($lista.Count -eq 0) { return }
        if ([string]::IsNullOrWhiteSpace($Path)) {
            $base = Get-Variable -Name scriptDir -ValueOnly -ErrorAction SilentlyContinue
            if ([string]::IsNullOrWhiteSpace("$base")) { return }
            $logDir = Join-Path "$base" "logs"
            if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null }
            $Path = Join-Path $logDir "saude_discos.log"
        }
        $agora = (Get-Date).ToString("yyyy-MM-dd HH:mm")
        $novas = @()
        foreach ($c in $lista) { $novas += "$agora | $(Format-CrystalDiskLine -Disk $c)" }
        $antigas = @()
        if (Test-Path $Path) { $antigas = @([System.IO.File]::ReadAllLines($Path)) }
        $todas = @($antigas) + @($novas)
        if ($todas.Count -gt 3000) { $todas = $todas[($todas.Count - 2500)..($todas.Count - 1)] }
        [System.IO.File]::WriteAllText($Path, (($todas -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)
    } catch {}
}

# ------------------------------------------------------------------------------
# DESLIGAMENTOS INESPERADOS (v2.2.79)
# Servidor que desliga "do nada" varias vezes na semana (falta de energia, fonte ruim,
# nobreak com bateria fraca, tela azul) corrompe o banco do Sismotel. O Windows registra:
#   Kernel-Power 41 = religou sem desligar direito (BugcheckCode<>0 = tela azul;
#                     PowerButtonTimestamp<>0 = botao segurado; senao energia/fonte)
#   EventLog 6008   = "o desligamento anterior foi inesperado" (mesmo fato do 41)
#   User32 1074     = desligamento/reinicio PROGRAMADO (usuario, Windows Update): nao alerta
# Avisa (escada Zero-Spam) com 4+ inesperados em 7 dias; 8+ = critico. Botao segurado nao conta.
# ------------------------------------------------------------------------------
function Get-ShutdownEventData {
    param($Event, [string]$Name)
    try {
        $x = [xml]$Event.ToXml()
        foreach ($d in @($x.Event.EventData.Data)) {
            if ("$($d.Name)" -eq $Name) { return "$($d.'#text')".Trim() }
        }
    } catch {}
    return ""
}

function Get-ShutdownCauseInfo {
    param([string]$BugcheckCode = "", [string]$PowerButton = "")
    if (-not [string]::IsNullOrWhiteSpace($BugcheckCode) -and $BugcheckCode -ne "0") {
        $cod = $BugcheckCode
        try { $cod = "0x" + ([long]$BugcheckCode).ToString("X") } catch {}
        return (New-Object PSObject -Property @{ Type = "TELA_AZUL"; Text = "tela azul (erro do Windows, driver ou memoria) - codigo $cod" })
    }
    if (-not [string]::IsNullOrWhiteSpace($PowerButton) -and $PowerButton -ne "0") {
        return (New-Object PSObject -Property @{ Type = "BOTAO"; Text = "botao de ligar segurado (desligamento forcado)" })
    }
    return (New-Object PSObject -Property @{ Type = "ENERGIA"; Text = "queda de energia, fonte ruim ou desligado na tomada" })
}

# Desligamentos dos ultimos $Days dias, mais recente primeiro.
# Cada item: When, Kind (INESPERADO/PROGRAMADO), CauseType, Cause, Source.
function Get-ShutdownHistory {
    param([int]$Days = 7)
    $res = @()
    $inicio = (Get-Date).AddDays(-$Days)
    $k41 = @()
    $e6008 = @()
    $e1074 = @()
    try { $k41 = @(Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "Microsoft-Windows-Kernel-Power"; Id = 41; StartTime = $inicio } -MaxEvents 200 -ErrorAction Stop) } catch {}
    try { $e6008 = @(Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "EventLog"; Id = 6008; StartTime = $inicio } -MaxEvents 200 -ErrorAction Stop) } catch {}
    try { $e1074 = @(Get-WinEvent -FilterHashtable @{ LogName = "System"; ProviderName = "User32"; Id = 1074; StartTime = $inicio } -MaxEvents 200 -ErrorAction Stop) } catch {}
    foreach ($e in $k41) {
        $ci = Get-ShutdownCauseInfo -BugcheckCode (Get-ShutdownEventData -Event $e -Name "BugcheckCode") -PowerButton (Get-ShutdownEventData -Event $e -Name "PowerButtonTimestamp")
        $res += (New-Object PSObject -Property @{ When = $e.TimeCreated; Kind = "INESPERADO"; CauseType = $ci.Type; Cause = $ci.Text; Source = "Kernel-Power 41" })
    }
    foreach ($e in $e6008) {
        # 6008 repete o mesmo desligamento do 41: so entra se nao houver 41 ate 15 min perto.
        $dup = $false
        foreach ($k in $k41) { if ([Math]::Abs(($k.TimeCreated - $e.TimeCreated).TotalMinutes) -le 15) { $dup = $true } }
        if (-not $dup) { $res += (New-Object PSObject -Property @{ When = $e.TimeCreated; Kind = "INESPERADO"; CauseType = "ENERGIA"; Cause = "desligamento inesperado (Windows nao registrou o motivo)"; Source = "EventLog 6008" }) }
    }
    foreach ($e in $e1074) {
        $proc = ""; $user = ""
        try { $proc = Split-Path ("$($e.Properties[0].Value)" -replace '\s*\(.*$', '') -Leaf } catch {}
        try { $user = "$($e.Properties[6].Value)" } catch {}
        $txt = "desligamento/reinicio programado"
        if ($user) { $txt += " por $user" }
        if ($proc) { $txt += " ($proc)" }
        $res += (New-Object PSObject -Property @{ When = $e.TimeCreated; Kind = "PROGRAMADO"; CauseType = "PROGRAMADO"; Cause = $txt; Source = "User32 1074" })
    }
    return @($res | Sort-Object When -Descending)
}

# Avalia a lista (testavel sem Windows real). Severity: 0 ok, 1 atencao, 2 critico.
function Test-UnexpectedShutdownDanger {
    param($Records, [int]$Threshold = 4)
    $lista = @(@($Records) | Where-Object { $null -ne $_ })
    $inesp = @($lista | Where-Object { "$($_.Kind)" -eq "INESPERADO" })
    # Botao segurado e acao de pessoa (nao defeito): aparece na lista, mas nao conta para avisar.
    $n = @($inesp | Where-Object { "$($_.CauseType)" -ne "BOTAO" }).Count
    $sev = 0
    if ($n -ge ($Threshold * 2)) { $sev = 2 } elseif ($n -ge $Threshold) { $sev = 1 }
    return (New-Object PSObject -Property @{
        HasDanger   = ($sev -gt 0)
        Severity    = $sev
        Count       = $n
        Energia     = @($inesp | Where-Object { "$($_.CauseType)" -eq "ENERGIA" }).Count
        TelaAzul    = @($inesp | Where-Object { "$($_.CauseType)" -eq "TELA_AZUL" }).Count
        Botao       = @($inesp | Where-Object { "$($_.CauseType)" -eq "BOTAO" }).Count
        Programados = @($lista | Where-Object { "$($_.Kind)" -eq "PROGRAMADO" }).Count
        Records     = $lista
    })
}

# Historico permanente em logs\desligamentos.log (sem repetir linhas ja gravadas).
function Write-ShutdownHistory {
    param($Records, [string]$Path = "")
    try {
        $lista = @(@($Records) | Where-Object { $null -ne $_ } | Sort-Object When)
        if ($lista.Count -eq 0) { return }
        if ([string]::IsNullOrWhiteSpace($Path)) {
            $base = Get-Variable -Name scriptDir -ValueOnly -ErrorAction SilentlyContinue
            if ([string]::IsNullOrWhiteSpace("$base")) { return }
            $logDir = Join-Path "$base" "logs"
            if (-not (Test-Path $logDir)) { New-Item -ItemType Directory -Path $logDir -Force -ErrorAction Stop | Out-Null }
            $Path = Join-Path $logDir "desligamentos.log"
        }
        $antigas = @()
        if (Test-Path $Path) { $antigas = @([System.IO.File]::ReadAllLines($Path)) }
        $ja = @{}
        foreach ($a in $antigas) { $ja[$a] = $true }
        $novas = @()
        foreach ($r in $lista) {
            $linha = "$(([datetime]$r.When).ToString('yyyy-MM-dd HH:mm:ss')) | $($r.Kind) | $($r.Cause) | $($r.Source)"
            if (-not $ja.ContainsKey($linha)) { $novas += $linha; $ja[$linha] = $true }
        }
        if ($novas.Count -eq 0) { return }
        $todas = @($antigas) + @($novas)
        if ($todas.Count -gt 3000) { $todas = $todas[($todas.Count - 2500)..($todas.Count - 1)] }
        [System.IO.File]::WriteAllText($Path, (($todas -join "`r`n") + "`r`n"), [System.Text.Encoding]::ASCII)
    } catch {}
}

# Linha do tempo (HTML de e-mail, so tabelas) dos desligamentos da semana.
function Get-ShutdownTimelineHtml {
    param($Check, [int]$Days = 7)
    if ($null -eq $Check) { return "" }
    $dias = @("domingo", "segunda", "ter&ccedil;a", "quarta", "quinta", "sexta", "s&aacute;bado")
    $corResumo = if ([int]$Check.Severity -ge 2) { "#dc2626" } else { "#d97706" }
    $html = @"
<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='margin:0 0 12px 0; border:1px solid #334155; border-radius:8px; background-color:#0f172a;'>
  <tr>
    <td width='118' align='center' valign='middle' bgcolor='$corResumo' style='background-color:$corResumo; color:#ffffff; padding:14px 6px; border-radius:7px 0 0 7px;'>
      <div style='font-size:34px; font-weight:800; line-height:1;'>$([int]$Check.Count)</div>
      <div style='font-size:12px; font-weight:800; margin-top:6px;'>EM $Days DIAS</div>
    </td>
    <td valign='middle' style='padding:12px 16px; color:#e2e8f0; font-size:14px; line-height:1.6;'>
      <div style='font-weight:800; font-size:15px; color:#ffffff;'>Desligamentos inesperados do servidor</div>
      <div>&#9889; Energia / fonte / tomada: <strong>$([int]$Check.Energia)</strong></div>
      <div>&#9888; Tela azul (erro do Windows): <strong>$([int]$Check.TelaAzul)</strong></div>
      <div>&#9673; Bot&atilde;o de ligar segurado: <strong>$([int]$Check.Botao)</strong></div>
      <div style='color:#94a3b8; font-size:12.5px;'>Desligamentos normais (programados) no per&iacute;odo: $([int]$Check.Programados) &mdash; esses n&atilde;o contam.</div>
    </td>
  </tr>
</table>
"@
    $linhas = ""
    # So os inesperados na lista (os programados ficam so na contagem acima).
    foreach ($r in @(@($Check.Records) | Where-Object { "$($_.Kind)" -eq "INESPERADO" } | Select-Object -First 15)) {
        $w = [datetime]$r.When
        $quando = "$($dias[[int]$w.DayOfWeek]) $($w.ToString('dd/MM')) &agrave;s $($w.ToString('HH:mm'))"
        $cor = "#94a3b8"; $tag = "normal"
        if ("$($r.Kind)" -eq "INESPERADO") {
            if ("$($r.CauseType)" -eq "TELA_AZUL") { $cor = "#f87171"; $tag = "tela azul" }
            elseif ("$($r.CauseType)" -eq "BOTAO") { $cor = "#fbbf24"; $tag = "for&ccedil;ado" }
            else { $cor = "#fb923c"; $tag = "energia" }
        }
        $linhas += "<tr><td style='padding:6px 8px; border-bottom:1px solid #1e293b; white-space:nowrap; color:#e2e8f0; font-size:13.5px;'><span style='color:$cor; font-size:16px;'>&#9679;</span> $quando</td><td style='padding:6px 8px; border-bottom:1px solid #1e293b; color:$cor; font-size:12.5px; font-weight:700; white-space:nowrap;'>$tag</td><td style='padding:6px 8px; border-bottom:1px solid #1e293b; color:#cbd5e1; font-size:13px;'>$(ConvertTo-HtmlSafe "$($r.Cause)")</td></tr>"
    }
    if ($linhas) {
        $html += "<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='border:1px solid #334155; border-radius:8px; background-color:#0f172a;'>$linhas</table>"
    }
    return $html
}

# Avalia o espaco livre de todos os discos fixos locais do servidor (testavel com -Drives).
# Limiares:
#   - Disco do banco: CRITICO < 8 GB (reserva Firebird), ATENCAO < 12 GB
#   - Outros discos fixos (ex.: C: do Windows sem backup nele): CRITICO < 3 GB, ATENCAO < 8 GB
# Devolve objeto com HasDanger, Severity (0..2), MetricMB (cresce conforme o espaco cai),
# BackupAffected (bool), DrivesLabel, DrivesBrief, AllDrives, AffectedDrives e Summary.
function Test-LowDiskSpaceDanger {
    param(
        [string]$DbPath = "",
        [string[]]$Destinations = @(),
        $Drives = $null
    )
    $dbRoot = ""
    try { if (-not [string]::IsNullOrWhiteSpace($DbPath) -and -not $DbPath.StartsWith("\")) { $dbRoot = [System.IO.Path]::GetPathRoot($DbPath).ToUpperInvariant() } } catch {}
    $sysRoot = ""
    try {
        if (-not [string]::IsNullOrWhiteSpace($env:SystemDrive)) { $sysRoot = ($env:SystemDrive.TrimEnd('\', '/') + "\").ToUpperInvariant() }
        else { $sysRoot = "C:\" }
    } catch { $sysRoot = "C:\" }
    $destRoots = @()
    foreach ($d in @($Destinations)) {
        try {
            if (-not [string]::IsNullOrWhiteSpace($d) -and -not $d.StartsWith("\") -and -not (Test-IsGoogleDrivePath -Path $d)) {
                $r = [System.IO.Path]::GetPathRoot($d).ToUpperInvariant()
                if (-not [string]::IsNullOrWhiteSpace($r) -and ($destRoots -notcontains $r)) { $destRoots += $r }
            }
        } catch {}
    }

    $rawDrives = @()
    if ($null -ne $Drives) {
        $rawDrives = @($Drives)
    } else {
        try {
            $rawDrives = @([System.IO.DriveInfo]::GetDrives() | Where-Object {
                $_.IsReady -and ($_.DriveType -eq [System.IO.DriveType]::Fixed) -and ($_.TotalSize -gt 0) -and
                (-not (Test-IsSystemReservedDrive -Path $_.Name)) -and (-not (Test-IsGoogleDrivePath -Path $_.Name))
            })
        } catch { $rawDrives = @() }
    }

    $avaliados = @()
    $afetados = @()
    $maxSev = 0
    $worstFreeMB = [double]999999999
    $backupAfetado = $false

    foreach ($drv in $rawDrives) {
        if ($null -eq $drv) { continue }
        $root = ""
        try { $root = "$($drv.Name)".Trim().ToUpperInvariant() } catch {}
        if ([string]::IsNullOrWhiteSpace($root)) { continue }
        if (-not $root.EndsWith("\")) { $root += "\" }
        $letter = $root.TrimEnd('\')
        $totalBytes = [double]0
        $freeBytes = [double]0
        try { $totalBytes = [double]$drv.TotalSize; $freeBytes = [double]$drv.AvailableFreeSpace } catch {}
        if ($totalBytes -le 0) { continue }
        $totalMB = [math]::Round($totalBytes / 1MB, 1)
        $freeMB = [math]::Round($freeBytes / 1MB, 1)
        $totalGB = [math]::Round($totalBytes / 1GB, 1)
        $freeGB = [math]::Round($freeBytes / 1GB, 1)
        $usedPct = [int][math]::Min(100, [math]::Max(0, [math]::Round((($totalBytes - $freeBytes) / $totalBytes) * 100, 0)))
        $volLabel = ""
        try { if (-not [string]::IsNullOrWhiteSpace("$($drv.VolumeLabel)")) { $volLabel = "$($drv.VolumeLabel)".Trim() } } catch {}

        $isDb = (-not [string]::IsNullOrWhiteSpace($dbRoot) -and ($root -ieq $dbRoot))
        $isBkp = ($destRoots -contains $root)
        $isSys = ($root -ieq $sysRoot)

        $sev = 0
        $statusTxt = "SAUDAVEL"
        if ($isDb) {
            if ($freeMB -lt $script:MinFreeDbDiskMB) { $sev = 2; $statusTxt = "CRITICO" }
            elseif ($freeMB -lt 12288) { $sev = 1; $statusTxt = "ATENCAO" }
        } else {
            if ($freeMB -lt 3072) { $sev = 2; $statusTxt = "CRITICO" }
            elseif ($freeMB -lt 8192) { $sev = 1; $statusTxt = "ATENCAO" }
        }

        $item = New-Object PSObject -Property @{
            Root          = $root
            Letter        = $letter
            VolumeLabel   = $volLabel
            FreeMB        = $freeMB
            TotalMB       = $totalMB
            FreeGB        = $freeGB
            TotalGB       = $totalGB
            UsedPct       = $usedPct
            IsDbDrive     = $isDb
            IsBackupDest  = $isBkp
            IsSystemDrive = $isSys
            Severity      = $sev
            Status        = $statusTxt
        }
        $avaliados += $item
        if ($sev -gt 0) {
            $afetados += $item
            if ($sev -gt $maxSev) { $maxSev = $sev }
            if ($freeMB -lt $worstFreeMB) { $worstFreeMB = $freeMB }
            if ($isDb -or $isBkp) { $backupAfetado = $true }
        }
    }

    $metricMB = if ($afetados.Count -gt 0) { [long][math]::Max(0, [math]::Round(15360 - $worstFreeMB, 0)) } else { [long]0 }
    $lettersTxt = (@($afetados | ForEach-Object { $_.Letter }) -join ", ")
    $briefParts = @($afetados | ForEach-Object { "$($_.Letter) $($_.FreeGB) GB livres de $($_.TotalGB) GB" })
    $allParts = @($avaliados | ForEach-Object {
        $pTxt = if ($_.IsDbDrive) { "banco" } elseif ($_.IsBackupDest) { "backup" } elseif ($_.IsSystemDrive) { "sistema" } else { "local" }
        "$($_.Letter) [$($_.Status)/$pTxt]: $($_.FreeGB) GB livres de $($_.TotalGB) GB ($($_.UsedPct)% usado)"
    })
    $summary = if ($afetados.Count -gt 0) {
        "Disco(s) com espaco baixo: $($briefParts -join '; '). Todos os discos: $($allParts -join ' | ')"
    } else {
        "Todos os discos fixos com espaco saudavel: $($allParts -join ' | ')"
    }

    return (New-Object PSObject -Property @{
        HasDanger      = ($maxSev -gt 0)
        Severity       = $maxSev
        MetricMB       = $metricMB
        BackupAffected = $backupAfetado
        DrivesLabel    = $lettersTxt
        DrivesBrief    = ($briefParts -join "; ")
        AffectedDrives = $afetados
        AllDrives      = $avaliados
        Summary        = $summary
    })
}

# Cartoes visuais (HTML de e-mail, so tabelas) do espaco livre em cada disco fixo do servidor.
function Get-DiskSpaceCardsHtml {
    param($SpaceCheck)
    if ($null -eq $SpaceCheck -or $null -eq $SpaceCheck.AllDrives) { return "" }
    $lista = @(@($SpaceCheck.AllDrives) | Where-Object { $null -ne $_ } | Sort-Object @{ Expression = { -([int]$_.Severity) } }, @{ Expression = { [double]$_.FreeMB } })
    $html = ""
    foreach ($d in $lista) {
        $sev = [int]$d.Severity
        $cor = "#16a34a"; $icone = "&#10004;"; $rotulo = "SAUD&Aacute;VEL"; $barCor = "#22c55e"
        if ($sev -ge 2) {
            $cor = "#dc2626"; $icone = "&#10006;"; $rotulo = "CR&Iacute;TICO"; $barCor = "#ef4444"
        } elseif ($sev -eq 1) {
            $cor = "#d97706"; $icone = "&#9888;"; $rotulo = "ATEN&Ccedil;&Atilde;O"; $barCor = "#f59e0b"
        }
        $papeis = @()
        if ($d.IsDbDrive) { $papeis += "banco do Sismotel" }
        if ($d.IsBackupDest) { $papeis += "backup" }
        if ($d.IsSystemDrive -and $papeis.Count -eq 0) { $papeis += "Windows / sistema - sem backup configurado" }
        elseif ($d.IsSystemDrive) { $papeis += "Windows" }
        $papelHtml = if ($papeis.Count -gt 0) { " &nbsp;<span style='font-size:12px; color:#93c5fd; font-weight:700;'>($($papeis -join ' &bull; '))</span>" } else { "" }
        $volTxt = if (-not [string]::IsNullOrWhiteSpace("$($d.VolumeLabel)")) { " - " + (ConvertTo-HtmlSafe "$($d.VolumeLabel)") } else { "" }
        $pct = [int]$d.UsedPct
        $explica = if ($sev -ge 2 -and $d.IsDbDrive) {
            "Abaixo da folga m&iacute;nima de 8 GB do Firebird. Libere espa&ccedil;o para proteger o Sismotel."
        } elseif ($sev -ge 2) {
            "Espa&ccedil;o muito baixo: o Windows pode ficar lento ou falhar ao gravar logs e atualiza&ccedil;&otilde;es."
        } elseif ($sev -eq 1 -and (-not $d.IsDbDrive) -and (-not $d.IsBackupDest)) {
            "Pouco espa&ccedil;o livre. Nenhuma rotina de backup usa este disco, mas vale limpar quando poss&iacute;vel."
        } elseif ($sev -eq 1) {
            "Espa&ccedil;o ficando apertado. Vale liberar arquivos desnecess&aacute;rios antes que afete as rotinas."
        } else {
            "Espa&ccedil;o livre com boa folga. Nada a fazer."
        }
        $html += @"
<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='margin:0 0 10px 0; border:1px solid #334155; border-radius:8px; background-color:#0f172a;'>
  <tr>
    <td width='118' align='center' valign='middle' bgcolor='$cor' style='background-color:$cor; color:#ffffff; padding:14px 6px; border-radius:7px 0 0 7px;'>
      <div style='font-size:28px; line-height:1;'>$icone</div>
      <div style='font-size:13px; font-weight:800; margin-top:6px; letter-spacing:0.4px;'>$rotulo</div>
      <div style='font-size:12px; margin-top:2px;'>$($d.FreeGB) GB livres</div>
    </td>
    <td valign='top' style='padding:12px 16px; color:#e2e8f0; font-size:14px; line-height:1.55;'>
      <div style='font-weight:800; font-size:15px; color:#ffffff;'>Disco $($d.Letter)$volTxt$papelHtml</div>
      <div style='margin-top:4px;'><strong>$($d.FreeGB) GB livres</strong> de $($d.TotalGB) GB ($pct% usado)</div>
      <table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='margin:6px 0; background-color:#1e293b; border-radius:4px;'>
        <tr>
          <td width='$pct%' height='8' bgcolor='$barCor' style='background-color:$barCor; border-radius:4px; font-size:1px; line-height:1px;'>&nbsp;</td>
          <td height='8' style='font-size:1px; line-height:1px;'>&nbsp;</td>
        </tr>
      </table>
      <div style='color:#cbd5e1; font-size:13px;'>$explica</div>
    </td>
  </tr>
</table>
"@
    }
    return $html
}

# Dispara (ou encerra) o aviso preventivo de espaco livre baixo em disco (no maximo 2 e-mails).
function Invoke-LowDiskSpaceCheck {
    param(
        [string]$DbPath = "",
        [string[]]$AllDestinations = @(),
        [double]$DbSizeMB = 0,
        $Drives = $null
    )
    $sp = Test-LowDiskSpaceDanger -DbPath $DbPath -Destinations $AllDestinations -Drives $Drives
    Log-Message "[SAUDE ESPACO] $($sp.Summary)"
    if ($sp.HasDanger) {
        $cardsSp = ""
        try { $cardsSp = Get-DiskSpaceCardsHtml -SpaceCheck $sp } catch {}
        $detSp = "ALERTA PREVENTIVO DE ESPACO EM DISCO: $($sp.Summary)"
        Send-BackupNotification -Status "AVISO_ESPACO" -SubjectInfo "Espaco em disco baixo ($($sp.DrivesLabel))" -BodyDetails $detSp -DbPath $DbPath -DbSize "$DbSizeMB" -AlertSeverity ([int]$sp.Severity) -AlertMetric ([long]$sp.MetricMB) -VisualHtml $cardsSp -SpaceDrivesLabel "$($sp.DrivesLabel)" -SpaceBrief "$($sp.DrivesBrief)" -SpaceAffectsBackup ([bool]$sp.BackupAffected)
    } else {
        try {
            $stSp = Get-TaskNotificationState -TaskName "_SERVIDOR_ESPACO"
            if ([int]$stSp.LowSpaceSent -gt 0) {
                if ([string]::IsNullOrWhiteSpace("$($stSp.LowSpaceOkSince)")) {
                    $stSp.LowSpaceOkSince = (Get-Date).ToString("o")
                } elseif (((Get-Date) - [DateTime]::Parse("$($stSp.LowSpaceOkSince)")).TotalDays -ge 7) {
                    $stSp.LowSpaceSent = 0; $stSp.LowSpaceLast = $null; $stSp.LowSpaceSeverity = 0; $stSp.LowSpaceMetric = -1; $stSp.LowSpaceOkSince = $null
                    Log-Message "[SAUDE ESPACO] Discos com espaco saudavel ha 7 dias: aviso preventivo de espaco encerrado (sem e-mail)."
                }
                Save-TaskNotificationState -TaskName "_SERVIDOR_ESPACO" -State $stSp
            }
        } catch {}
    }
    return $sp
}

# Dados basicos do servidor para o check-up (WMI com limite de tempo).
function Get-ServerSystemInfo {
    $info = New-Object PSObject -Property @{ Os = ""; Cpu = ""; RamGB = -1; RamFreeGB = -1; UptimeDays = -1 }
    try {
        $sc = @'
$os = Get-WmiObject -Class Win32_OperatingSystem -ErrorAction Stop | Select-Object -First 1
$cpu = Get-WmiObject -Class Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
New-Object PSObject -Property @{
    Os     = "$($os.Caption)".Trim()
    RamKB  = [double]$os.TotalVisibleMemorySize
    FreeKB = [double]$os.FreePhysicalMemory
    Boot   = "$($os.LastBootUpTime)"
    Cpu    = "$($cpu.Name)".Trim()
}
'@
        $r = @(Invoke-MecScriptWithTimeout -ScriptText $sc -TimeoutMs 8000) | Select-Object -First 1
        if ($null -ne $r) {
            $info.Os = "$($r.Os)"
            $info.Cpu = ("$($r.Cpu)" -replace '\s+', ' ')
            if ([double]$r.RamKB -gt 0) { $info.RamGB = [math]::Round([double]$r.RamKB / 1MB, 1) }
            if ([double]$r.FreeKB -ge 0) { $info.RamFreeGB = [math]::Round([double]$r.FreeKB / 1MB, 1) }
            try { $boot = [System.Management.ManagementDateTimeConverter]::ToDateTime("$($r.Boot)"); $info.UptimeDays = [math]::Round(((Get-Date) - $boot).TotalDays, 1) } catch {}
        }
    } catch {}
    return $info
}

# Check-up do servidor (e-mail de boas-vindas, v2.2.79): veredito geral em semaforo +
# saude dos discos (CrystalDiskInfo, temperatura), desligamentos dos ultimos 30 dias,
# espaco do disco do banco e dados do sistema. Tudo testavel com dados injetados.
function Get-ServerCheckupHtml {
    param([string]$DbPath = "", [string[]]$Destinations = @(), $CdiDisks = $null, $ShutdownRecords = $null, $SysInfo = $null, [double]$DbFreeGB = -1)
    $achados = @()
    $cdi = @()
    if ($null -ne $CdiDisks) { $cdi = @(@($CdiDisks) | Where-Object { $null -ne $_ }) } else { $cdi = @(Get-CrystalDiskInfoReport | Where-Object { $null -ne $_ }) }
    $recs = @()
    if ($null -ne $ShutdownRecords) { $recs = @(@($ShutdownRecords) | Where-Object { $null -ne $_ }) } else { $recs = @(Get-ShutdownHistory -Days 30) }
    $sys = if ($null -ne $SysInfo) { $SysInfo } else { Get-ServerSystemInfo }

    # Discos
    $problemaDisco = $false
    foreach ($c in $cdi) {
        $nome = "Disco $(@($c.Letters) -join ' ') ($(ConvertTo-HtmlSafe "$($c.Model)"))"
        if ("$($c.Health)" -eq "Bad") { $achados += @{ N = 2; T = "$nome est&aacute; <strong>CR&Iacute;TICO</strong>: trocar o quanto antes." }; $problemaDisco = $true }
        elseif ("$($c.Health)" -eq "Caution") { $achados += @{ N = 1; T = "$nome com <strong>sinais de desgaste</strong>: programar a troca." }; $problemaDisco = $true }
        if ([int]$c.TemperatureC -ge 55) { $achados += @{ N = 1; T = "$nome est&aacute; <strong>quente ($([int]$c.TemperatureC) &deg;C)</strong>: conferir ventila&ccedil;&atilde;o e poeira." }; $problemaDisco = $true }
    }
    if ($cdi.Count -eq 0) { $achados += @{ N = 0; T = "Sa&uacute;de dos discos: n&atilde;o foi poss&iacute;vel ler agora (o MEC Shield tenta de novo toda madrugada)." } }
    elseif (-not $problemaDisco) { $achados += @{ N = 0; T = "Todos os $($cdi.Count) disco(s) est&atilde;o <strong>saud&aacute;veis</strong> e com temperatura normal." } }

    # Energia (30 dias)
    # 30 dias: 5+ = atencao, 10+ = critico (o aviso semanal usa 3+ em 7 dias).
    $pwr = Test-UnexpectedShutdownDanger -Records $recs -Threshold 5
    $nDesl = [int]$pwr.Count
    if ($nDesl -ge 10) { $achados += @{ N = 2; T = "O servidor <strong>desligou sozinho $nDesl vezes</strong> nos &uacute;ltimos 30 dias: verificar nobreak e fonte." } }
    elseif ($nDesl -ge 5) { $achados += @{ N = 1; T = "O servidor desligou sozinho <strong>$nDesl vezes</strong> nos &uacute;ltimos 30 dias: vale conferir o nobreak." } }
    elseif ($nDesl -ge 1) { $achados += @{ N = 0; T = "$nDesl desligamento(s) inesperado(s) em 30 dias (aceit&aacute;vel se faltou luz)." } }
    else { $achados += @{ N = 0; T = "Nenhum desligamento inesperado nos &uacute;ltimos 30 dias." } }

    # Espaco do disco do banco
    if ($DbFreeGB -lt 0 -and -not [string]::IsNullOrWhiteSpace($DbPath) -and -not $DbPath.StartsWith("\")) {
        try { $di = New-Object System.IO.DriveInfo([System.IO.Path]::GetPathRoot($DbPath)); if ($di.IsReady) { $DbFreeGB = [math]::Round($di.AvailableFreeSpace / 1GB, 1) } } catch {}
    }
    if ($DbFreeGB -ge 0) {
        if ($DbFreeGB -lt 8) { $achados += @{ N = 2; T = "Disco do banco com <strong>s&oacute; $DbFreeGB GB livres</strong>: liberar espa&ccedil;o (m&iacute;nimo 8 GB)." } }
        elseif ($DbFreeGB -lt 20) { $achados += @{ N = 1; T = "Disco do banco com $DbFreeGB GB livres: est&aacute; ficando apertado." } }
        else { $achados += @{ N = 0; T = "Disco do banco com <strong>$DbFreeGB GB livres</strong>." } }
    }

    # Memoria
    if ([double]$sys.RamGB -gt 0 -and [double]$sys.RamGB -lt 4) { $achados += @{ N = 1; T = "Pouca mem&oacute;ria RAM ($($sys.RamGB) GB): o Sismotel pode ficar lento." } }

    $pior = 0
    foreach ($a in $achados) { if ([int]$a.N -gt $pior) { $pior = [int]$a.N } }
    $vCor = "#16a34a"; $vIcone = "&#10004;"; $vRotulo = "SERVIDOR SAUD&Aacute;VEL"; $vTexto = "Nada de errado encontrado na instala&ccedil;&atilde;o. O MEC Shield continua vigiando todos os dias."
    if ($pior -eq 1) { $vCor = "#d97706"; $vIcone = "&#9888;"; $vRotulo = "PONTOS DE ATEN&Ccedil;&Atilde;O"; $vTexto = "O servidor funciona, mas tem itens que merecem cuidado (veja abaixo)." }
    if ($pior -ge 2) { $vCor = "#dc2626"; $vIcone = "&#10006;"; $vRotulo = "PRECISA DE CUIDADO"; $vTexto = "Encontramos problema que pode derrubar o servidor ou o banco. Resolver logo." }

    $lista = ""
    foreach ($a in ($achados | Sort-Object { - [int]$_.N })) {
        $cor = if ([int]$a.N -ge 2) { "#f87171" } elseif ([int]$a.N -eq 1) { "#fbbf24" } else { "#4ade80" }
        $lista += "<div style='margin:3px 0;'><span style='color:$cor; font-size:15px;'>&#9679;</span> $($a.T)</div>"
    }
    $html = "<table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='margin:0 0 12px 0; border:1px solid #334155; border-radius:8px; background-color:#0f172a;'><tr><td width='118' align='center' valign='middle' bgcolor='$vCor' style='background-color:$vCor; color:#ffffff; padding:14px 6px; border-radius:7px 0 0 7px;'><div style='font-size:30px; line-height:1;'>$vIcone</div><div style='font-size:12.5px; font-weight:800; margin-top:6px;'>$vRotulo</div></td><td valign='middle' style='padding:12px 16px; color:#e2e8f0; font-size:14px; line-height:1.55;'><div style='font-weight:700; color:#ffffff; margin-bottom:4px;'>$vTexto</div>$lista</td></tr></table>"

    $sub = "font-size:12px; color:#94a3b8; font-weight:800; text-transform:uppercase; letter-spacing:0.5px; margin:14px 0 6px 0;"
    if ($cdi.Count -gt 0) {
        $html += "<div style='$sub'>Discos (lidos pelo CrystalDiskInfo)</div>"
        $html += Get-DiskHealthCardsHtml -Disks $cdi -DbPath $DbPath -Destinations $Destinations
    }
    $html += "<div style='$sub'>Energia: desligamentos dos &uacute;ltimos 30 dias</div>"
    if ($nDesl -gt 0) { $html += Get-ShutdownTimelineHtml -Check $pwr -Days 30 }
    else { $html += "<div style='color:#4ade80; font-size:14px;'>&#10004; Nenhum desligamento inesperado. Desligamentos normais no per&iacute;odo: $([int]$pwr.Programados).</div>" }

    $linhasSys = @()
    if ("$($sys.Os)") { $linhasSys += "<tr><td width='36%' style='padding:4px 0; color:#94a3b8;'>Windows:</td><td style='padding:4px 0; color:#e2e8f0;'>$(ConvertTo-HtmlSafe "$($sys.Os)")</td></tr>" }
    if ("$($sys.Cpu)") { $linhasSys += "<tr><td style='padding:4px 0; color:#94a3b8;'>Processador:</td><td style='padding:4px 0; color:#e2e8f0;'>$(ConvertTo-HtmlSafe "$($sys.Cpu)")</td></tr>" }
    if ([double]$sys.RamGB -gt 0) { $linhasSys += "<tr><td style='padding:4px 0; color:#94a3b8;'>Mem&oacute;ria RAM:</td><td style='padding:4px 0; color:#e2e8f0;'>$($sys.RamGB) GB ($($sys.RamFreeGB) GB livres agora)</td></tr>" }
    if ([double]$sys.UptimeDays -ge 0) { $linhasSys += "<tr><td style='padding:4px 0; color:#94a3b8;'>Ligado h&aacute;:</td><td style='padding:4px 0; color:#e2e8f0;'>$($sys.UptimeDays) dia(s) sem reiniciar</td></tr>" }
    if ($linhasSys.Count -gt 0) {
        $html += "<div style='$sub'>Sistema</div><table role='presentation' border='0' cellpadding='0' cellspacing='0' width='100%' style='font-size:13.5px;'>$($linhasSys -join '')</table>"
    }
    return $html
}

# Texto (ASCII, varias linhas) para log e e-mail: disco fisico de cada pasta, SMART,
# todos os discos do servidor e os erros de disco que o Windows registrou.
function Get-StorageHealthReport {
    param([string[]]$Paths, [int]$Days = 7)
    $linhas = @()
    try {
        $smart = Get-SmartPredictFailureMap
        $letras = @()
        foreach ($p in $Paths) {
            if ([string]::IsNullOrWhiteSpace($p) -or $p.StartsWith("\")) { continue }
            $r = [System.IO.Path]::GetPathRoot($p)
            if ([string]::IsNullOrWhiteSpace($r) -or $letras -contains $r) { continue }
            $letras += $r
            $d = Get-PhysicalDiskOfPath -Path $r
            if ($null -eq $d) { $linhas += "$r -> disco fisico nao identificado"; continue }
            $sm = Test-SmartPredictFailure -Disk $d -Map $smart
            $smTxt = if ($sm -eq $true) { "SMART: FALHA PREVISTA" } elseif ($sm -eq $false) { "SMART: ok" } else { "SMART: sem leitura" }
            $linhas += "$r -> Disco $($d.Index): $($d.Model) ($($d.Interface)) | status Windows: $($d.Status) | $smTxt"
        }
        try {
            $drivesScript = @'
Get-WmiObject -Class Win32_DiskDrive -ErrorAction Stop | Sort-Object Index | ForEach-Object {
    $sz = if ($null -ne $_.Size) { [long]$_.Size } else { [long]0 }
    New-Object PSObject -Property @{
        Index         = [int]$_.Index
        Model         = "$($_.Model)"
        InterfaceType = "$($_.InterfaceType)"
        Size          = $sz
        Status        = "$($_.Status)"
        PNPDeviceID   = "$($_.PNPDeviceID)"
    }
}
'@
            $todos = @(Invoke-MecScriptWithTimeout -ScriptText $drivesScript -TimeoutMs 5000)
            if ($todos.Count -gt 0) {
                $lista = @()
                foreach ($t in $todos) {
                    $sm = Test-SmartPredictFailure -Disk (New-Object PSObject -Property @{ PnpId = "$($t.PNPDeviceID)" }) -Map $smart
                    $smTxt = if ($sm -eq $true) { ", SMART FALHA PREVISTA" } else { "" }
                    $lista += "Disco $($t.Index) $("$($t.Model)".Trim()) [$($t.InterfaceType), $([math]::Round($t.Size / 1GB)) GB, $($t.Status)$smTxt]"
                }
                $linhas += "Discos do servidor: $($lista -join ' | ')"
            }
        } catch {}
        # v2.2.79: leitura do CrystalDiskInfo (o mesmo veredito que o tecnico ve na tela).
        $cdi = @(Get-CrystalDiskInfoReport | Where-Object { $null -ne $_ })
        if ($cdi.Count -gt 0) {
            foreach ($c in $cdi) { $linhas += "CrystalDiskInfo: $(Format-CrystalDiskLine -Disk $c)" }
        } else {
            $linhas += "CrystalDiskInfo: sem leitura ($($script:CdiLastError))"
        }
        $ev = @(Get-DiskErrorEventSummary -Days $Days)
        if ($ev.Count -eq 0) {
            $linhas += "Eventos de disco/NTFS/WHEA nos ultimos $Days dias: nenhum"
        } else {
            foreach ($e in $ev) {
                $dTxt = if ($e.Disks.Count -gt 0) { " no Disco $($e.Disks -join ',')" } else { "" }
                $quando = $(try { $e.Last.ToString("dd/MM HH:mm") } catch { "?" })
                $linhas += "Evento $($e.Provider) $($e.Id) x$($e.Count)$dTxt (ultimo $quando): $(Get-DiskEventMeaning -Provider $e.Provider -Id $e.Id)"
            }
            $linhas += "(Eventos do Windows sao informativos: o aviso preventivo de disco so dispara com CrystalDiskInfo em ATENCAO/RUIM.)"
        }
        $linhas += "Recomendado: conferir os discos no CrystalDiskInfo e testar a memoria (mdsched) fora do horario de pico."
    } catch {
        $linhas += "Diagnostico de disco indisponivel: $($_.Exception.Message)"
    }
    return ($linhas -join "`n")
}

# Avaliacao preventiva de saude fisica dos discos envolvidos no banco/backup.
# Usada na auditoria diaria para alertar (com escada Zero-Spam) antes que um HD falhe de vez.
# v2.2.79: o CrystalDiskInfo e o juiz. Disco lido por ele:
#   Bad = alerta (conta como "piorou"); Caution = alerta; Good = eventos do Windows
#   desse disco NAO alertam (so ficam no log/relatorio).
# Disco que o CrystalDiskInfo nao leu: SMART do Windows + eventos de disco (regra antiga).
# Ntfs 55/98/137/140 e sistema de arquivos (chkdsk resolve), nao defeito fisico: nunca alerta sozinho.
# -CdiDisks: $null = roda o CrystalDiskInfo; @() = sem leitura (testes).
function Test-ProactiveDiskDanger {
    param([string[]]$Paths, $SmartMap = $null, $RecentEvents = $null, $CdiDisks = $null)
    $reasons = @()
    $smartFail = $false
    $cdiLinhas = @()
    $cobertosCdi = @()
    $cdi = @()
    $setoresRuins = [long]-1
    $critico = $false
    try {
        $sm = if ($null -ne $SmartMap) { $SmartMap } else { Get-SmartPredictFailureMap }
        $cdi = @()
        if ($null -eq $CdiDisks) { $cdi = @(Get-CrystalDiskInfoReport | Where-Object { $null -ne $_ }) }
        else { $cdi = @($CdiDisks | Where-Object { $null -ne $_ }) }
        $checkedDisks = @()
        foreach ($p in @($Paths)) {
            if ([string]::IsNullOrWhiteSpace($p) -or $p.StartsWith("\")) { continue }
            $d = Get-PhysicalDiskOfPath -Path $p
            if ($null -eq $d) { continue }
            if ($checkedDisks -contains "$($d.Index)") { continue }
            $c = Find-CrystalDiskForLetter -Disks $cdi -Letter "$($d.Letter)"
            if ($null -ne $c -and "$($c.Health)" -ne "Unknown") {
                $checkedDisks += "$($d.Index)"
                $cobertosCdi += "$($d.Index)"
                $linhaC = Format-CrystalDiskLine -Disk $c
                $cdiLinhas += "Disco $($d.Index): $linhaC"
                if ("$($c.Health)" -eq "Bad" -or "$($c.Health)" -eq "Caution") {
                    $nRuins = Get-CrystalBadSectorCount -Disk $c
                    if ($nRuins -ge 0) { if ($setoresRuins -lt 0) { $setoresRuins = [long]0 }; $setoresRuins += $nRuins }
                }
                if ("$($c.Health)" -eq "Bad") {
                    $smartFail = $true
                    $reasons += "CrystalDiskInfo classificou o Disco $($d.Index) como RUIM: $linhaC"
                } elseif ("$($c.Health)" -eq "Caution") {
                    # v2.2.79 (dono: "nao avisar por qualquer coisa"): ATENCAO so vira e-mail com
                    # sinal forte de desgaste. Poucos setores realocados e estaveis = so registro.
                    if (Test-CrystalCautionIsSerious -Disk $c) {
                        $reasons += "CrystalDiskInfo classificou o Disco $($d.Index) como ATENCAO: $linhaC"
                    } else {
                        $cdiLinhas += "(Disco $($d.Index) em ATENCAO leve: so registrado, sem e-mail)"
                    }
                }
                continue
            }
            if ("$($d.Interface)" -eq "USB" -and $d.Status -eq "OK") { continue }
            $checkedDisks += "$($d.Index)"
            if ((Test-SmartPredictFailure -Disk $d -Map $sm) -eq $true) {
                $smartFail = $true
                $reasons += "SMART preve falha iminente no Disco $($d.Index) ($($d.Model))"
            }
        }
        $todosCobertos = ($checkedDisks.Count -gt 0 -and $cobertosCdi.Count -eq $checkedDisks.Count)
        $evs = if ($null -ne $RecentEvents) { @($RecentEvents) } else { @(Get-DiskErrorEventSummary -Days 1) }
        foreach ($ev in $evs) {
            if ($null -eq $ev) { continue }
            $id = [int]$ev.Id
            $cnt = [int]$ev.Count
            $prov = "$($ev.Provider)"
            # v2.2.79: Ntfs (sistema de arquivos) nunca alerta sozinho.
            if ($prov -match "Ntfs") { continue }
            # Zero-Spam (v2.2.78): evento so conta se for de um disco do banco/destinos.
            # Evento de pendrive/HD externo ou de disco que nao guarda backup nao alerta.
            # Evento sem disco identificado so conta com volume alto (>= 5 em 24h).
            $evDisks = @($ev.Disks | Where-Object { $null -ne $_ -and "$_" -ne "" })
            $doMeuDisco = $false
            $meuSemCdi = $false
            foreach ($ed in $evDisks) {
                if ($checkedDisks -contains "$ed") {
                    $doMeuDisco = $true
                    if ($cobertosCdi -notcontains "$ed") { $meuSemCdi = $true }
                }
            }
            if ($evDisks.Count -gt 0 -and -not $doMeuDisco) { continue }
            # Disco ja lido pelo CrystalDiskInfo: o veredito dele vale mais que o log do Windows.
            if ($doMeuDisco -and -not $meuSemCdi) { continue }
            if ($evDisks.Count -eq 0 -and $todosCobertos) { continue }
            $minimo = if ($doMeuDisco) { 3 } else { 5 }
            if ($prov -eq "disk" -and $id -eq 52 -and $doMeuDisco) {
                $critico = $true
                $reasons += "Evento critico disk $id x$cnt nas ultimas 24h ($(Get-DiskEventMeaning -Provider $prov -Id $id))"
            } elseif ($prov -eq "disk" -and ($id -eq 7 -or $id -eq 52 -or $id -eq 154) -and $cnt -ge $minimo) {
                $reasons += "Evento critico disk $id x$cnt nas ultimas 24h ($(Get-DiskEventMeaning -Provider $prov -Id $id))"
            } elseif ($prov -eq "disk" -and ($id -eq 51 -or $id -eq 153) -and $cnt -ge 5) {
                $reasons += "Instabilidade severa disk $id x$cnt nas ultimas 24h ($(Get-DiskEventMeaning -Provider $prov -Id $id))"
            }
        }
    } catch {}
    $cdiTxt = if ($cdiLinhas.Count -gt 0) { $cdiLinhas -join "; " } elseif ($cdi.Count -gt 0) { "CrystalDiskInfo leu $($cdi.Count) disco(s), nenhum do banco/destinos" } else { "CrystalDiskInfo sem leitura ($($script:CdiLastError))" }
    return (New-Object PSObject -Property @{
        HasDanger     = ($reasons.Count -gt 0)
        SmartFail     = $smartFail
        Summary       = ($reasons -join "; ")
        CrystalUsed   = ($cobertosCdi.Count -gt 0)
        Severity      = $(if ($smartFail -or $critico) { 2 } elseif ($reasons.Count -gt 0) { 1 } else { 0 })
        BadSectors    = $setoresRuins
        CrystalDisks  = $cdi
        CrystalReport = $cdiTxt
    })
}

# Pastas temporarias que deram leitura instavel ficam "suspeitas" por alguns dias:
# as rotinas seguintes preferem outra pasta e voltam a testar a original depois.
function Get-SuspectTempDirs {
    $f = Join-Path $scriptDir "temp_suspeito.json"
    $out = @()
    try {
        if (Test-Path $f) {
            $raw = Read-JsonStateSafe -Path $f; if ($null -eq $raw) { $raw = New-Object PSObject }
            foreach ($e in @($raw.Pastas)) {
                if ($null -eq $e -or [string]::IsNullOrWhiteSpace("$($e.Pasta)") -or [string]::IsNullOrWhiteSpace("$($e.Ate)")) { continue }
                try { if ([DateTime]::Parse("$($e.Ate)") -gt (Get-Date)) { $out += $e } } catch {}
            }
        }
    } catch {}
    return $out
}

function Test-SuspectTempDir {
    param([string]$Path)
    if ([string]::IsNullOrWhiteSpace($Path)) { return $false }
    foreach ($e in @(Get-SuspectTempDirs)) {
        if ("$($e.Pasta)".TrimEnd('\') -ieq $Path.TrimEnd('\')) { return $true }
    }
    return $false
}

function Add-SuspectTempDir {
    param([string]$Path, [int]$Days = 7, [string]$Motivo = "")
    if ([string]::IsNullOrWhiteSpace($Path)) { return }
    $f = Join-Path $scriptDir "temp_suspeito.json"
    try {
        Invoke-WithMecLock -Name "State" -Script {
            $lista = @(Get-SuspectTempDirs | Where-Object { "$($_.Pasta)".TrimEnd('\') -ine $Path.TrimEnd('\') })
            $motivoClean = $Motivo
            if ($motivoClean.Length -gt 300) { $motivoClean = $motivoClean.Substring(0, 300) }
            $lista += (New-Object PSObject -Property @{ Pasta = $Path; Ate = (Get-Date).AddDays($Days).ToString("o"); Motivo = $motivoClean })
            Save-JsonState -Path $f -Data @{ Pastas = $lista } -Depth 4
        }
    } catch {
        Log-Message "Aviso: nao foi possivel registrar a pasta suspeita '$Path': $_"
    }
}

# Coleta unidades locais fixas saudaveis (nao reservadas, nao Google Drive) e raizes locais
# de outras tarefas configuradas, para que rotinas apenas de rede (ex.: BKP_EXTERNO) nao
# fiquem presas ao C: quando outro disco local (ex.: D:) tem espaco de sobra.
function Get-ExtraLocalTempRoots {
    $roots = @()
    try {
        if ($null -ne $global:configData -and $null -ne $global:configData.Tasks) {
            foreach ($tk in @($global:configData.Tasks)) {
                if ($null -eq $tk.Destinations) { continue }
                foreach ($d in @($tk.Destinations)) {
                    if ([string]::IsNullOrWhiteSpace($d) -or $d.StartsWith("\") -or (Test-IsGoogleDrivePath -Path $d)) { continue }
                    $r = [System.IO.Path]::GetPathRoot($d)
                    if ([string]::IsNullOrWhiteSpace($r) -or -not (Test-Path $r)) { continue }
                    if (Test-IsSystemReservedDrive -Path $r) { continue }
                    if ($roots -notcontains $r) { $roots += $r }
                }
            }
        }
    } catch {}
    try {
        $fixed = @([System.IO.DriveInfo]::GetDrives() | Where-Object {
            $_.IsReady -and ($_.DriveType -eq [System.IO.DriveType]::Fixed) -and ($_.TotalSize -gt 0) -and
            (-not (Test-IsSystemReservedDrive -Path $_.Name)) -and (-not (Test-IsGoogleDrivePath -Path $_.Name))
        })
        foreach ($drv in $fixed) {
            $r = "$($drv.Name)"
            if (-not [string]::IsNullOrWhiteSpace($r) -and ($roots -notcontains $r)) { $roots += $r }
        }
    } catch {}
    return @($roots)
}

# Escolhe a pasta temporaria (FBK + GZ). Ordem:
#   1) destino local da tarefa em OUTRO DISCO FISICO que o do banco (sem SMART falhando)
#   2) destino local da tarefa em outra particao (letra diferente do banco)
#   3) qualquer destino local da tarefa (inclusive o disco do banco, com a folga de 8 GB)
#   4) a pasta do sistema (temp_backup), se estiver fora do disco do banco
#   5) outro disco fixo local (ExtraRoots, fora do banco: outro disco fisico -> outra particao)
#   6) a pasta do sistema (temp_backup), se estiver no mesmo disco do banco
#   7) o proprio disco do banco (FIBS_TEMP, com a folga fixa de 8 GB) - evita que BKP_EXTERNO
#      trave por causa de C: apertado quando D: (banco) tem centenas de GB livres
#   8) uma pasta suspeita, se for a unica com espaco (melhor que ficar sem backup)
# Cada candidato so vale se tiver espaco e aceitar gravacao de fato. -ExcludeRoots
# tira unidades da disputa (rodada 2 em outro disco/particao).
function Select-BackupTempDir {
    param([string[]]$Destinations, [string]$DbDrive, [double]$DbSizeMB, [string[]]$ExcludeRoots = @(), [string[]]$ExtraRoots = @())
    $recusadas = @()
    $suspeitasPuladas = @()
    $skippedSysLowSpace = $false
    $locais = @($Destinations | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not $_.StartsWith("\") -and -not (Test-IsGoogleDrivePath -Path $_) })
    $extras = @($ExtraRoots | Where-Object { -not [string]::IsNullOrWhiteSpace($_) -and -not $_.StartsWith("\") -and -not (Test-IsGoogleDrivePath -Path $_) -and -not (Test-IsSystemReservedDrive -Path $_) })
    $dbCands = @()
    if (-not [string]::IsNullOrWhiteSpace($DbDrive) -and -not $DbDrive.StartsWith("\") -and (Test-Path $DbDrive) -and -not (Test-IsSystemReservedDrive -Path $DbDrive) -and -not (Test-IsGoogleDrivePath -Path $DbDrive)) {
        $dbCands = @($DbDrive)
    }
    $dbDisk = Get-PhysicalDiskOfPath -Path $DbDrive
    $smart = if ($null -ne $dbDisk) { Get-SmartPredictFailureMap } else { @{} }

    $fallbackTemp = Join-Path $scriptDir "temp_backup"
    $fbRoot = [System.IO.Path]::GetPathRoot($fallbackTemp)
    $fbIsDbDrive = (-not [string]::IsNullOrWhiteSpace($fbRoot) -and -not [string]::IsNullOrWhiteSpace($DbDrive) -and ($fbRoot -ieq $DbDrive))
    $fbFreeOk = $false
    if (-not [string]::IsNullOrWhiteSpace($fbRoot) -and ($ExcludeRoots -notcontains $fbRoot) -and (Test-Path $fbRoot)) {
        if ((Get-DriveFreeMB -Path $fallbackTemp) -ge (Get-ProcessingRequiredMB -Path $fallbackTemp -DbDrive $DbDrive -DbSizeMB $DbSizeMB -Factor 1.5)) {
            $fbFreeOk = $true
        } else {
            $skippedSysLowSpace = $true
        }
    }

    $etapas = @(
        @{ Passo = "DISCO_FISICO";        Fonte = $locais;  Tipo = "CAND" }
        @{ Passo = "PARTICAO";            Fonte = $locais;  Tipo = "CAND" }
        @{ Passo = "QUALQUER";            Fonte = $locais;  Tipo = "CAND" }
        @{ Passo = "PASTA_SISTEMA_OUTRO"; Fonte = @();      Tipo = "SYS_OUTRO" }
        @{ Passo = "EXTRA_DISCO_FISICO";  Fonte = $extras;  Tipo = "CAND" }
        @{ Passo = "EXTRA_PARTICAO";      Fonte = $extras;  Tipo = "CAND" }
        @{ Passo = "PASTA_SISTEMA_BANCO"; Fonte = @();      Tipo = "SYS_BANCO" }
        @{ Passo = "DISCO_DO_BANCO";      Fonte = $dbCands; Tipo = "CAND" }
    )

    foreach ($et in $etapas) {
        $passo = $et.Passo
        if ($et.Tipo -eq "SYS_OUTRO" -or $et.Tipo -eq "SYS_BANCO") {
            if ($et.Tipo -eq "SYS_OUTRO" -and $fbIsDbDrive) { continue }
            if ($et.Tipo -eq "SYS_BANCO" -and -not $fbIsDbDrive) { continue }
            if ($fbFreeOk) {
                if (Test-SuspectTempDir -Path $fallbackTemp) {
                    if ($suspeitasPuladas -notcontains $fallbackTemp) { $suspeitasPuladas += $fallbackTemp }
                } elseif (Test-WritableDirectory -Path $fallbackTemp) {
                    return @{ Dir = $fallbackTemp; Recusadas = $recusadas; Criterio = "PASTA_DO_SISTEMA"; SkippedSystemLowSpace = $skippedSysLowSpace }
                }
            }
            continue
        }

        if (($passo -eq "DISCO_FISICO" -or $passo -eq "EXTRA_DISCO_FISICO") -and $null -eq $dbDisk) { continue }
        foreach ($candDest in @($et.Fonte)) {
            $candDrive = [System.IO.Path]::GetPathRoot($candDest)
            if ([string]::IsNullOrWhiteSpace($candDrive) -or -not (Test-Path $candDrive)) { continue }
            if ($ExcludeRoots -contains $candDrive) { continue }
            if ($passo -eq "DISCO_FISICO" -or $passo -eq "EXTRA_DISCO_FISICO") {
                $cd = Get-PhysicalDiskOfPath -Path $candDrive
                if ($null -eq $cd -or $cd.Index -eq $dbDisk.Index) { continue }
                if ((Test-SmartPredictFailure -Disk $cd -Map $smart) -eq $true) { continue }
            } elseif ($passo -eq "PARTICAO" -or $passo -eq "EXTRA_PARTICAO") {
                if ($candDrive -ieq $DbDrive) { continue }
            }
            if ((Get-DriveFreeMB -Path $candDrive) -lt (Get-ProcessingRequiredMB -Path $candDrive -DbDrive $DbDrive -DbSizeMB $DbSizeMB -Factor 1.5)) { continue }
            $candidateTemp = Join-Path $candDrive "FIBS_TEMP"
            if ($recusadas -contains $candidateTemp) { continue }
            if (Test-SuspectTempDir -Path $candidateTemp) {
                if ($suspeitasPuladas -notcontains $candidateTemp) { $suspeitasPuladas += $candidateTemp }
                continue
            }
            if (Test-WritableDirectory -Path $candidateTemp -Hide) {
                return @{ Dir = $candidateTemp; Recusadas = $recusadas; Criterio = $passo; SkippedSystemLowSpace = $skippedSysLowSpace }
            }
            $recusadas += $candidateTemp
        }
    }

    foreach ($s in $suspeitasPuladas) {
        $hide = ((Split-Path $s -Leaf) -eq "FIBS_TEMP")
        if (Test-WritableDirectory -Path $s -Hide:$hide) {
            return @{ Dir = $s; Recusadas = $recusadas; Criterio = "SUSPEITA"; SkippedSystemLowSpace = $skippedSysLowSpace }
        }
    }
    return @{ Dir = $null; Recusadas = $recusadas; Criterio = ""; SkippedSystemLowSpace = $skippedSysLowSpace }
}

# Ultimo recurso (v2.2.61): quando todas as rodadas falham na conferencia, guarda o GZ
# mesmo assim como "<prefixo>-<seq>.GZ.NAO_CONFERIDO" no 1o destino LOCAL com espaco.
# A extensao propositalmente NAO e .GZ/.zip: fica fora da retencao, da auditoria, do
# monitor de destinos e da numeracao. So o mais recente por pasta (substitui o anterior).
function Save-UnverifiedBackupCopy {
    param([string]$GzPath, [string]$Prefix, [string]$Seq, [string[]]$Destinations)
    try {
        if ([string]::IsNullOrWhiteSpace($GzPath) -or -not (Test-Path $GzPath)) { return "" }
        $len = (Get-Item $GzPath).Length
        if ($len -le 0) { return "" }
        $nome = "$Prefix-$Seq.GZ.NAO_CONFERIDO"
        foreach ($d in @($Destinations)) {
            if ([string]::IsNullOrWhiteSpace($d) -or $d.StartsWith("\\")) { continue }
            if (-not (Test-Path $d)) { continue }
            $raiz = [System.IO.Path]::GetPathRoot($d)
            $totalMB = 0
            try { $totalMB = (New-Object System.IO.DriveInfo($raiz)).TotalSize / 1MB } catch {}
            $precisaMB = [math]::Ceiling($len / 1MB) + (Get-DiskReserveMB -TotalMB $totalMB -IsDbDrive $false)
            if ((Get-DriveFreeMB -Path $raiz) -lt $precisaMB) {
                Log-Message "Copia NAO conferida: sem espaco com folga em $d (precisa ~$precisaMB MB). Tentando o proximo destino."
                continue
            }
            $alvo = Join-Path $d $nome
            Copy-Item -Path $GzPath -Destination $alvo -Force -ErrorAction Stop
            if ((Get-Item $alvo).Length -ne $len) {
                Remove-Item $alvo -Force -ErrorAction SilentlyContinue
                continue
            }
            Get-ChildItem -Path $d -Filter "$Prefix-*.NAO_CONFERIDO" -ErrorAction SilentlyContinue |
                Where-Object { -not $_.PSIsContainer -and $_.Name -ne $nome } |
                ForEach-Object { Remove-Item $_.FullName -Force -ErrorAction SilentlyContinue }
            return $alvo
        }
    } catch {
        Log-Message "Aviso: nao foi possivel guardar a copia NAO conferida: $_"
    }
    return ""
}

function Format-ShaShort {
    param([string]$Hash)
    if ([string]::IsNullOrWhiteSpace($Hash) -or $Hash.Length -lt 16) { return "(nao lido)" }
    return $Hash.Substring(0, 16)
}

# PORTAO DE INTEGRIDADE do GZ contra o .fbk de origem:
#   leitor .NET -> re-conferencia apos 3s -> 7-Zip (segunda opiniao independente).
# Se tudo divergir, rele o .fbk do disco e diz se a ORIGEM mudou entre leituras
# (disco/memoria instavel: SourceUnstable) ou se o defeito foi do compactador.
# Devolve @{ Ok; Reason; SourceUnstable; Detail }.
function Invoke-BackupGzIntegrityGate {
    param([string]$GzPath, [string]$FbkPath, [string]$EntryName, [long]$Size, [string]$Sha)
    $verif = Test-BackupGzIntegrity -GzPath $GzPath -ExpectedEntryName $EntryName -ExpectedSize $Size -ExpectedSha256 $Sha
    if (-not $verif.Ok) {
        # Pequena pausa (antivirus/flush de disco) e uma re-conferencia antes de descartar
        Log-Message "Aviso: Primeira conferencia do GZ acusou divergencia ($($verif.Reason)). Aguardando 3s para re-conferencia..."
        Start-Sleep -Seconds 3
        [System.GC]::Collect()
        $verif = Test-BackupGzIntegrity -GzPath $GzPath -ExpectedEntryName $EntryName -ExpectedSize $Size -ExpectedSha256 $Sha
    }
    if ($verif.Ok) { return @{ Ok = $true; Reason = $verif.Reason; SourceUnstable = $false; Detail = "" } }

    $m7 = $null
    if ($null -ne (Find-7zExe)) {
        # O 7-Zip descompacta para a memoria (conferindo o CRC do ZIP) e o conteudo
        # precisa ter exatamente o tamanho e o SHA-256 do .fbk original.
        Log-Message "Aviso: o leitor .NET desta maquina diverge ($($verif.Reason)). Conferindo o conteudo pelo 7-Zip..."
        $m7 = Get-ZipEntrySha256Via7z -ArchivePath $GzPath -EntryName $EntryName
        if ($null -ne $m7 -and $m7.BytesRead -eq $Size -and $m7.Hash -eq $Sha) {
            return @{ Ok = $true; Reason = "Conteudo conferido por SHA-256 pelo 7-Zip (o leitor .NET desta maquina divergiu: $($verif.Reason))"; SourceUnstable = $false; Detail = "" }
        } elseif ($null -ne $m7) {
            Log-Message "Aviso: a conferencia pelo 7-Zip tambem diverge: leu $($m7.BytesRead) de $Size bytes."
        }
    }

    # Diagnostico: o .fbk ainda e o mesmo que foi medido antes de compactar?
    $releitura = Get-Sha256OfFile -Path $FbkPath
    $gzTxt = if ($null -ne $m7 -and -not [string]::IsNullOrWhiteSpace($m7.Hash)) { Format-ShaShort $m7.Hash } else { "(sem 7-Zip)" }
    $instavel = $false
    if (-not [string]::IsNullOrWhiteSpace($releitura) -and $releitura -ne $Sha) {
        $instavel = $true
        $detalhe = "LEITURA INSTAVEL DA ORIGEM: o mesmo .fbk, sem ninguem gravar nele, deu outro SHA-256 ao ser lido de novo (1a leitura $(Format-ShaShort $Sha)..., releitura $(Format-ShaShort $releitura)..., conteudo do GZ $gzTxt...). Disco ou memoria RAM devolvendo dados diferentes."
    } elseif ([string]::IsNullOrWhiteSpace($releitura)) {
        $detalhe = "Nao foi possivel reler o .fbk para diagnostico (conteudo do GZ $gzTxt...)."
    } else {
        $detalhe = "Origem estavel (releitura do .fbk igual a 1a leitura $(Format-ShaShort $Sha)...; conteudo do GZ $gzTxt...): o defeito ocorreu na compactacao/gravacao do GZ."
    }
    Log-Message "Diagnostico: $detalhe"
    return @{ Ok = $false; Reason = $verif.Reason; SourceUnstable = $instavel; Detail = $detalhe }
}

# Pasta do fail-safe (ultima linha). Prefere um disco diferente do banco e so grava
# no disco do banco se, apos a copia, sobrar a folga de 8 GB: encher o disco
# do Firebird derrubaria o Sismotel. Em outro disco, sobra no minimo a reserva de 5 GB.
function Select-FailSafeDirectory {
    param([string]$DbPath, [double]$GzSizeMB)
    $dbRoot = [System.IO.Path]::GetPathRoot($DbPath)
    $candidatos = @()
    if ((Test-Path "D:\") -and -not (Test-IsSystemReservedDrive -Path "D:\") -and -not (Test-IsGoogleDrivePath -Path "D:\")) { $candidatos += "D:\BKP_SISMOTEL" }
    if (-not (Test-IsSystemReservedDrive -Path "C:\")) { $candidatos += "C:\BKP_SISMOTEL" }
    foreach ($c in $candidatos) {
        if (Test-IsSystemReservedDrive -Path $c) { continue }
        $root = [System.IO.Path]::GetPathRoot($c)
        try {
            $di = New-Object System.IO.DriveInfo($root)
            if (-not $di.IsReady) { continue }
            $freeAfterMB = ($di.AvailableFreeSpace / 1MB) - $GzSizeMB
            $minFolgaMB = Get-DiskReserveMB -TotalMB ($di.TotalSize / 1MB) -IsDbDrive $true
            if ($root -eq $dbRoot -and $freeAfterMB -lt $minFolgaMB) {
                Log-Message "Fail-safe: '$c' fica no mesmo disco do banco e ficaria com pouca folga ($([math]::Round($freeAfterMB)) MB). Disco ignorado para proteger o Firebird."
                continue
            }
            if ($freeAfterMB -lt (Get-DiskReserveMB -TotalMB ($di.TotalSize / 1MB) -IsDbDrive $false)) {
                Log-Message "Fail-safe: '$c' ficaria com menos de $($script:MinFreeDiskMB) MB livres ($([math]::Round($freeAfterMB)) MB). Disco ignorado."
                continue
            }
            return $c
        } catch {}
    }
    return $null
}

# Le so o cabecalho PE do executavel. Um binario x64 (0x8664) nao roda em Windows
# 32-bit: o Process.Start falha com o erro 193 (incidente da v2.2.58 na RECEPCAO).
# x86 (0x014C) roda em todos (nativo no 32-bit, WoW64 no 64-bit).
function Test-PeRunnableHere {
    param([string]$Path)
    $fs = $null
    try {
        $fs = New-Object System.IO.FileStream($Path, [System.IO.FileMode]::Open, [System.IO.FileAccess]::Read, [System.IO.FileShare]::ReadWrite)
        $buf = New-Object byte[] 4096
        $n = $fs.Read($buf, 0, $buf.Length)
        if ($n -lt 64 -or $buf[0] -ne 0x4D -or $buf[1] -ne 0x5A) { return $false }
        $pe = [BitConverter]::ToInt32($buf, 0x3C)
        if ($pe -lt 0 -or ($pe + 6) -gt $n) { return $false }
        if ($buf[$pe] -ne 0x50 -or $buf[$pe + 1] -ne 0x45) { return $false }
        $machine = [BitConverter]::ToUInt16($buf, $pe + 4)
        if ($machine -eq 0x014C) { return $true }
        if ($machine -eq 0x8664) { return [Environment]::Is64BitOperatingSystem }
        return $false
    } catch {
        return $false
    } finally {
        if ($null -ne $fs) { $fs.Close() }
    }
}

# Somente o 7-Zip entregue pelo instalador, na pasta do sistema. Nunca um 7z.exe do
# PATH ou de Program Files: o servico roda como SYSTEM (risco de executavel plantado)
# e um 7-Zip antigo (< 15) nao aceita -bso0/-bsp0.
function Find-7zExe {
    foreach ($nome in @("7z.exe", "7za.exe")) {
        $p = Join-Path $scriptDir $nome
        if ((Test-Path $p) -and (Test-PeRunnableHere -Path $p)) { return $p }
    }
    return $null
}

# Executa o 7-Zip lendo stdout/stderr em paralelo (sem deadlock de pipe cheio).
# Nunca lanca excecao: devolve Started/ExitCode/StdErr/TimedOut.
function Invoke-7zProcess {
    param([string]$Arguments, [int]$TimeoutMs = 3600000)
    $exe = Find-7zExe
    if (-not $exe) { return @{ Started = $false; ExitCode = -1; StdErr = "7-Zip nao encontrado na pasta do sistema ou nao executavel neste Windows."; TimedOut = $false } }
    $p = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = $Arguments
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $p) { return @{ Started = $false; ExitCode = -1; StdErr = "Process.Start nao devolveu o processo do 7-Zip."; TimedOut = $false } }
        try { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
        $outTask = Start-StreamReadToEnd -Reader $p.StandardOutput
        $errTask = Start-StreamReadToEnd -Reader $p.StandardError
        if (-not $p.WaitForExit($TimeoutMs)) {
            try { $p.Kill() } catch {}
            # Espera o processo morrer de fato: senao o arquivo parcial continua travado
            try { $p.WaitForExit(60000) | Out-Null } catch {}
            return @{ Started = $true; ExitCode = -1; StdErr = "Timeout de $([int]($TimeoutMs / 60000)) minutos excedido no 7-Zip."; TimedOut = $true }
        }
        $p.WaitForExit()
        $err = "$(Complete-StreamReadToEnd -TaskOrState $errTask)".Trim()
        $null = Complete-StreamReadToEnd -TaskOrState $outTask
        return @{ Started = $true; ExitCode = $p.ExitCode; StdErr = $err; TimedOut = $false }
    } catch {
        # Win32Exception (193 = binario de outra arquitetura, 5 = acesso negado, antivirus...)
        return @{ Started = $false; ExitCode = -1; StdErr = "$($_.Exception.Message)"; TimedOut = $false }
    } finally {
        if ($null -ne $p) { try { $p.Dispose() } catch {} }
    }
}

function Compress-BackupWith7z {
    param([string]$FbkPath, [string]$GzPath)
    if (-not (Find-7zExe)) { return $false }
    # 7z "a" num arquivo existente ACRESCENTA ao ZIP antigo: o destino precisa estar livre
    if (Test-Path $GzPath) {
        try { Remove-Item $GzPath -Force -ErrorAction Stop }
        catch { Log-Message "Aviso: 7-Zip nao usado: o arquivo $GzPath ja existe e nao pode ser removido ($($_.Exception.Message))."; return $false }
    }
    $r = Invoke-7zProcess -Arguments "a -tzip -mx3 -mmt=on -bso0 -bsp0 -y `"$GzPath`" `"$FbkPath`""
    if (-not $r.Started) { Log-Message "Aviso: Falha ao executar 7-Zip para compactacao ($($r.StdErr))."; return $false }
    if ($r.TimedOut) { Log-Message "Aviso: $($r.StdErr)"; return $false }
    if ($r.ExitCode -ne 0) { Log-Message "Aviso: Erro no 7-Zip (Codigo $($r.ExitCode)): $($r.StdErr)"; return $false }
    return ((Test-Path $GzPath) -and ((Get-Item $GzPath).Length -gt 0))
}

function Expand-7zArchive {
    param([string]$ArchivePath, [string]$DestDir, [string]$Filter = "*.fbk")
    if (-not (Find-7zExe)) { throw "7-Zip nao encontrado na pasta do sistema ou nao executavel neste Windows." }
    $DestDir = $DestDir.TrimEnd('\')
    # Sobra de extracao anterior faria a auditoria restaurar o backup errado
    foreach ($s in @(Get-ChildItem -Path $DestDir -Filter $Filter -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })) {
        Remove-Item $s.FullName -Force -ErrorAction Stop
    }
    $r = Invoke-7zProcess -Arguments "e -y -bso0 -bsp0 `"$ArchivePath`" `"$Filter`" -o`"$DestDir`""
    if (-not $r.Started) { throw "7-Zip nao pode ser executado: $($r.StdErr)" }
    if ($r.TimedOut) { throw "$($r.StdErr)" }
    if ($r.ExitCode -ne 0) { throw "Erro no 7-Zip ao extrair (Codigo $($r.ExitCode)): $($r.StdErr)" }
    $extracted = @(Get-ChildItem -Path $DestDir -Filter $Filter -ErrorAction SilentlyContinue | Where-Object { -not $_.PSIsContainer })
    if ($extracted.Count -ne 1) { throw "Esperado 1 arquivo $Filter apos extracao via 7-Zip; encontrados $($extracted.Count)." }
    return $extracted[0].FullName
}

# Conferencia independente do conteudo de uma entrada do ZIP, descompactada pelo
# proprio 7-Zip direto para a memoria (stdout), sem disco temporario. Usada so quando
# o leitor .NET da maquina diverge (SRVCC, banco > 2 GB): o GZ so e aceito se o 7-Zip
# devolver exatamente o mesmo tamanho e o mesmo SHA-256 do .fbk original.
# Devolve @{ Hash; BytesRead } ou $null.
function Get-ZipEntrySha256Via7z {
    param([string]$ArchivePath, [string]$EntryName)
    $exe = Find-7zExe
    if (-not $exe) { return $null }
    $p = $null
    try {
        $psi = New-Object System.Diagnostics.ProcessStartInfo
        $psi.FileName = $exe
        $psi.Arguments = "e -so -bsp0 -y `"$ArchivePath`" `"$EntryName`""
        $psi.RedirectStandardOutput = $true
        $psi.RedirectStandardError = $true
        $psi.UseShellExecute = $false
        $psi.CreateNoWindow = $true
        $p = [System.Diagnostics.Process]::Start($psi)
        if ($null -eq $p) { return $null }
        try { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
        $errTask = Start-StreamReadToEnd -Reader $p.StandardError
        $metrics = Get-Sha256OfStreamWithMetrics -Stream $p.StandardOutput.BaseStream
        $p.WaitForExit()
        if ($p.ExitCode -ne 0) {
            $err = "$(Complete-StreamReadToEnd -TaskOrState $errTask)".Trim()
            Log-Message "Aviso: conferencia pelo 7-Zip retornou codigo $($p.ExitCode): $err"
            return $null
        }
        $null = Complete-StreamReadToEnd -TaskOrState $errTask
        return $metrics
    } catch {
        Log-Message "Aviso: conferencia pelo 7-Zip nao executou ($($_.Exception.Message))."
        return $null
    } finally {
        if ($null -ne $p) { try { $p.Dispose() } catch {} }
    }
}

# Gera o .GZ (container ZIP, exigido pelo Sismotel) a partir do .fbk.
#   Method AUTO   = 7-Zip da pasta do sistema; se nao houver ou falhar, ZipFile do .NET
#   Method 7ZIP   = so 7-Zip (devolve "" se nao conseguir)
#   Method DOTNET = so ZipFile do .NET
# Devolve "7ZIP" ou "DOTNET" (metodo que gerou o arquivo). Nunca usa Compress-Archive
# (nao existe no PS 4 e recusa extensao .GZ: incidente da v2.2.58).
function New-BackupGzArchive {
    param([string]$FbkPath, [string]$GzPath, [ValidateSet("AUTO", "7ZIP", "DOTNET")][string]$Method = "AUTO")
    if ($Method -ne "DOTNET" -and $null -ne (Find-7zExe)) {
        Log-Message "Tentando compactacao rapida com 7-Zip..."
        if (Compress-BackupWith7z -FbkPath $FbkPath -GzPath $GzPath) { return "7ZIP" }
    }
    if ($Method -eq "7ZIP") { return "" }
    Log-Message "Compactando com motor nativo .NET ZipFile (fallback seguro)..."
    if (Test-Path $GzPath) { Remove-Item $GzPath -Force -ErrorAction Stop }
    try {
        Add-Type -AssemblyName System.IO.Compression -ErrorAction SilentlyContinue
        Add-Type -AssemblyName System.IO.Compression.FileSystem -ErrorAction Stop
    } catch {
        [System.Reflection.Assembly]::LoadWithPartialName("System.IO.Compression") | Out-Null
        [System.Reflection.Assembly]::LoadWithPartialName("System.IO.Compression.FileSystem") | Out-Null
    }
    if ($null -eq ("System.IO.Compression.ZipFile" -as [type]) -and $null -ne (Find-7zExe)) {
        if (Compress-BackupWith7z -FbkPath $FbkPath -GzPath $GzPath) { return "7ZIP" }
    }
    $zip = $null
    try {
        $zip = [System.IO.Compression.ZipFile]::Open($GzPath, [System.IO.Compression.ZipArchiveMode]::Create)
        [System.IO.Compression.ZipFileExtensions]::CreateEntryFromFile($zip, $FbkPath, (Split-Path $FbkPath -Leaf), [System.IO.Compression.CompressionLevel]::Optimal) | Out-Null
    } finally {
        # Sem isto, uma falha no meio deixava o .GZ travado e a 2a tentativa nao conseguia apaga-lo
        if ($null -ne $zip) { $zip.Dispose() }
    }
    return "DOTNET"
}

# Execucao de programa externo lendo stdout/stderr em paralelo (sem deadlock de
# buffer cheio) e com credenciais Firebird por variavel de ambiente.
function Invoke-ExternalTool {
    param([string]$FilePath, [string]$Arguments, [hashtable]$Environment = @{}, [int]$TimeoutMs = 300000)
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $FilePath
    $psi.Arguments = $Arguments
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.UseShellExecute = $false
    $psi.CreateNoWindow = $true
    foreach ($k in $Environment.Keys) { $psi.EnvironmentVariables[$k] = [string]$Environment[$k] }
    $p = [System.Diagnostics.Process]::Start($psi)
    try { $p.PriorityClass = [System.Diagnostics.ProcessPriorityClass]::BelowNormal } catch {}
    $outTask = Start-StreamReadToEnd -Reader $p.StandardOutput
    $errTask = Start-StreamReadToEnd -Reader $p.StandardError
    $timedOut = $false
    if (-not $p.WaitForExit($TimeoutMs)) {
        $timedOut = $true
        try { $p.Kill() } catch {}
        $p.WaitForExit()
    }
    $result = (New-Object PSObject -Property @{
        ExitCode = $(if ($timedOut) { -1 } else { $p.ExitCode })
        TimedOut = $timedOut
        StdOut   = (Complete-StreamReadToEnd -TaskOrState $outTask)
        StdErr   = (Complete-StreamReadToEnd -TaskOrState $errTask)
    })
    $p.Dispose()
    return $result
}

# ==============================================================================
# Identifica quando o gbak falhou por nao conseguir abrir/gravar o arquivo temporario (.fbk ou log)
# na pasta temporaria selecionada (ex.: SRVFLOW E:\FIBS_TEMP recusando escrita do gbak).
function Test-GbakTempDirError {
    param([string]$ErrorText)
    if ([string]::IsNullOrWhiteSpace($ErrorText)) { return $false }
    return ($ErrorText -match '(?i)cannot open backup file|cannot open status and error output file|corrupted and unreadable|corrompido e ileg|Access is denied|Acesso negado|not enough space|disk is full|I/O error.*(open|CreateFile|write)')
}

# Modo biblioteca (testes Pester): carrega as funcoes e para aqui, sem executar nada.
if ($env:MECSHIELD_LIBRARY_MODE -eq "1") { return }
# ==============================================================================

Convert-PlainPasswordsInConfig

# INTERCEPTADOR: RESET DO ESTADO DE BOAS-VINDAS (-ResetWelcomeState)
if ($ResetWelcomeState) {
    Reset-WelcomeEmailState
    exit 0
}

# INTERCEPTADOR: ENVIO MANUAL DE BOAS-VINDAS / CHECK-UP (-SendWelcomeEmail)
if ($SendWelcomeEmail) {
    Log-Message "======================================================"
    Log-Message "SOLICITACAO RECEBIDA: Enviando e-mail de Boas-Vindas / Check-up (-SendWelcomeEmail)..."
    $global:configData = Read-ConfigData
    $global:mailSent = $false
    Send-WelcomeEmail
    if ($global:mailSent) {
        $stFile = Join-Path $scriptDir "fibs_state.json"
        if (Test-Path $stFile) {
            $st = Read-JsonStateSafe -Path $stFile
            if ($null -ne $st) {
                $st.WelcomeEmailSent = $true
                try { Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $stFile -Data $st -Depth 5 } } catch {}
            }
        }
        Log-Message "E-mail de Boas-Vindas entregue com sucesso."
        Log-Message "======================================================"
        exit 0
    } else {
        Log-Message "ATENCAO: Nao foi possivel entregar o e-mail de Boas-Vindas."
        Log-Message "======================================================"
        exit 1
    }
}

# INTERCEPTADOR: EXECUCAO DE AUDITORIA (-RunAuditOnly)
# O servico chama com -ScheduledAudit (uma vez por dia, respeitando a data da ultima
# auditoria). O botao da interface chama sem ele (sob demanda). Um mutex impede duas
# auditorias ao mesmo tempo disputando a mesma sandbox.
if ($RunAuditOnly) {
    Log-Message "======================================================"
    Log-Message "SOLICITACAO RECEBIDA: Executando Diagnostico de Integridade (-RunAuditOnly)..."
    $global:configData = Read-ConfigData
    if ($ScheduledAudit -and -not $ForceAudit) {
        $pAud = if ($null -ne $global:configData) { $global:configData.Preferences } else { $null }
        $auditOn = if ($null -ne $pAud -and $null -ne $pAud.EnableDailyAudit) { [bool]$pAud.EnableDailyAudit } else { $true }
        if (-not $auditOn) {
            Log-Message "Auditoria diaria desativada nas preferencias."
            exit 0
        }
        if ((Get-AuditState).LastAuditDate -eq (Get-Date -Format "yyyy-MM-dd")) {
            Log-Message "Auditoria diaria ja realizada hoje. Nada a fazer."
            exit 0
        }
    }
    $auditMutex = New-MecNamedMutex -Name "Audit"
    if (-not (Enter-MecMutex -Mutex $auditMutex -TimeoutMs 0)) {
        Log-Message "Outra auditoria ja esta em andamento. Esta solicitacao foi ignorada para nao disputar a sandbox."
        exit 0
    }
    try {
        $null = Invoke-DatabaseHealthAudit -TaskName $TaskName
    } finally {
        Exit-MecMutex $auditMutex
    }
    $resultadoAuditoria = $script:LastAuditVerdict
    Log-Message "Diagnostico de integridade concluido. Resultado: $resultadoAuditoria"
    Log-Message "======================================================"
    if ($resultadoAuditoria -eq "OK") { exit 0 } else { exit 1 }
}

# INTERCEPTADOR: VERIFICACAO DE SAUDE DO BACKUP EXTERNO (-CheckExternalHealth)
if ($CheckExternalHealth) {
    Log-Message "======================================================"
    Log-Message "MONITOR DE BACKUP: Verificando se os destinos possuem backup recente (-CheckExternalHealth)..."

    # Este monitor roda por conta propria (tarefa agendada horaria), INDEPENDENTE de o
    # backup ter rodado ou nao. E ele que cobre o caso critico: servidor desligado,
    # servico parado ou rotina travada -- situacoes em que a rotina de backup nunca
    # chega a avaliar os destinos e, sem este monitor, ninguem seria avisado.
    $global:configData = Read-ConfigData
    if ($null -eq $global:configData -or $null -eq $global:configData.Tasks) {
        Log-Message "ERRO: config.json ilegivel ou sem tarefas para monitorar."
        exit 1
    }

    # O monitor so observa: nunca derruba conexoes de rede (quem resolve o erro 1219
    # e a rotina de backup, que tem a trava) e nunca segura a trava de backup durante
    # as verificacoes (rede lenta faria a rotina seguinte desistir). Ele apenas
    # confere, por um instante, se ha backup rodando para limpar um arquivo de lock
    # orfao que a interface mostraria como "EXECUTANDO".
    try {
        $script:BackupMutex = New-MecNamedMutex -Name "Backup"
        if (Enter-MecMutex -Mutex $script:BackupMutex -TimeoutMs 0) {
            try {
                if (Test-Path $lockFile) {
                    Log-Message "Arquivo de lock orfao encontrado sem backup em execucao. Removendo: $lockFile"
                    Remove-Item $lockFile -Force -ErrorAction SilentlyContinue
                }
            } finally {
                Exit-MecMutex $script:BackupMutex
            }
        }
    } catch {}

    try {
        $checked = 0
        foreach ($t in $global:configData.Tasks) {
            if ($null -ne $t.Enabled -and [bool]$t.Enabled -eq $false) {
                Log-Message "Tarefa '$($t.TaskName)' esta pausada. Monitoramento ignorado."
                continue
            }
            if ($null -eq $t.Destinations -or @($t.Destinations).Count -eq 0) { continue }

            # Respeita o liga/desliga por tarefa (checkbox na tela de Editar Tarefa).
            # Ausente no config = ligado, para nao mudar o comportamento de quem ja esta instalado.
            $alertarEsta = if ($null -ne $t.AlertOnMissingBackup) { [bool]$t.AlertOnMissingBackup } else { $true }
            if (-not $alertarEsta) {
                Log-Message "Tarefa '$($t.TaskName)': aviso de backup ausente DESLIGADO nas configuracoes da tarefa. Ignorada pelo monitor."
                continue
            }

            # Resolve unidade mapeada (Z:\) para UNC, pois sob a conta SYSTEM ela nao existe
            $dests = @()
            foreach ($d in $t.Destinations) {
                if ([string]::IsNullOrWhiteSpace($d)) { continue }
                $dests += (Resolve-MappedDrivePath $d.Trim())
            }
            if ($dests.Count -eq 0) { continue }

            Log-Message "Monitorando tarefa '$($t.TaskName)' -> $($dests -join ' | ')"
            Test-ExternalDestinationsHealth -TaskName $t.TaskName -Destinations $dests
            $checked++
        }
    } finally {}

    Log-Message "Monitor concluido. $checked tarefa(s) verificada(s)."
    Log-Message "======================================================"
    exit 0
}

# INTERCEPTADOR: TESTE DE ACESSO A REDE COMO SYSTEM (-TestNetworkAccess, botao da interface)
if ($TestNetworkAccess) {
    Log-Message "Teste de acesso a rede solicitado pela interface (conta: $([System.Security.Principal.WindowsIdentity]::GetCurrent().Name))."
    $testDir = Join-Path $scriptDir "temp"
    try {
        Invoke-NetworkAccessTestFromRequest -RequestFile (Join-Path $testDir "network_test_request.txt") -ResultFile (Join-Path $testDir "network_test_result.txt")
        Log-Message "Teste de acesso a rede concluido."
    } catch {
        Log-Message "Falha no teste de acesso a rede: $_"
    }
    exit 0
}

# INTERCEPTADOR: VERIFICACAO DE ATUALIZACAO SOB DEMANDA (-CheckUpdateOnly)
if ($CheckUpdateOnly) {
    Log-Message "======================================================"
    Log-Message "SOLICITACAO RECEBIDA: Verificando atualizacoes online sob demanda (-CheckUpdateOnly)..."
    $script:LiveUpdateInstalou = $false
    Invoke-MecLiveUpdate -Force:$ForceUpdate
    # Pedido pelo painel: o instalador fecha o painel a forca (taskkill) e, em modo
    # silencioso, nao reabre. So reabre se algo foi realmente instalado.
    if ($ReopenPanel -and $script:LiveUpdateInstalou) {
        $painel = Join-Path $scriptDir "MEC_Shield.exe"
        $aberto = @(Get-Process -Name "MEC_Shield" -ErrorAction SilentlyContinue).Count -gt 0
        if (-not $aberto -and (Test-Path $painel)) {
            try {
                Start-Process -FilePath $painel -ArgumentList "/atualizado" -WorkingDirectory $scriptDir
                Log-Message "[LIVEUPDATE] Painel reaberto apos a atualizacao."
            } catch {
                Log-Message "[LIVEUPDATE AVISO] Nao foi possivel reabrir o painel: $_"
            }
        }
    }
    Log-Message "Verificacao de atualizacoes concluida."
    Log-Message "======================================================"
    exit 0
}

# 2. SHIELD DE CONCORRENCIA: mutex do Windows impede duas rotinas no banco ao mesmo tempo
$lockResult = Enter-BackupLock -TaskName $TaskName -Manual:$Manual -MaxWaitSec 300
if ($lockResult -eq "Duplicate") {
    Log-Message "DISPARO CONCORRENTE IGNORADO: A rotina da tarefa '$TaskName' ja esta em andamento. Execucao duplicada cancelada com seguranca."
    exit 0
}
if ($lockResult -ne "Acquired") {
    Log-Message "ALERTA DE PROTECAO: Outra rotina de backup ainda estava em andamento apos 5 minutos. Para proteger o banco em producao, esta execucao foi ignorada (o monitor horario alerta se o atraso persistir)."
    exit 0
}

# Trap global para capturar excecoes criticas
trap {
    try {
        $timestamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"
        $errLine = "[$timestamp] [$TaskName] ERRO CRITICO NAO TRATADO: $_"
        Write-Host $errLine
        if ($null -ne $logFile) { Add-Content -Path $logFile -Value $errLine -Encoding UTF8 -ErrorAction SilentlyContinue }
        # Monitor, auditoria e atualizacao nao sao a rotina de backup: registram o erro
        # sem mexer no estado de falha/alerta das tarefas.
        if (-not ($CheckExternalHealth -or $RunAuditOnly -or $CheckUpdateOnly)) {
            Send-BackupNotification -Status "FALHA" -SubjectInfo "Erro Critico na Tarefa $TaskName" -BodyDetails $errLine
        }
    } catch {}

    # Limpeza tolerante a nulo: numa falha precoce (ex.: banco inacessivel) estas
    # variaveis ainda nao existem.
    foreach ($tmp in @($tempFbk, $tempGz, $gbakLog)) {
        if (-not [string]::IsNullOrWhiteSpace($tmp)) {
            try { if (Test-Path $tmp) { Remove-Item $tmp -Force -ErrorAction SilentlyContinue } } catch {}
        }
    }
    try { Exit-BackupLock } catch {}
    exit 1
}

Log-Message "======================================================"
Log-Message "Iniciando rotina de backup (Modo Resiliente 24/7 - Blindado)..."
$global:routineTimer = [System.Diagnostics.Stopwatch]::StartNew()
$global:gbakTimer    = New-Object System.Diagnostics.Stopwatch
$global:zipTimer     = New-Object System.Diagnostics.Stopwatch
$fbkSizeMB           = 0
$gzSizeMB           = 0

if (-not (Test-Path $configFile)) {
    Log-Message "ERRO: Arquivo config.json nao encontrado em: $configFile"
    Exit-BackupLock
    exit 1
}

# Carrega as configuracoes (com fallback para a ultima copia valida config.json.bak)
$global:configData = Read-ConfigData
if ($null -eq $global:configData) {
    Log-Message "ERRO: config.json ilegivel e sem copia de seguranca valida (config.json.bak)."
    Exit-BackupLock
    exit 1
}

# Converte credenciais em texto puro para forma criptografada (uma unica vez por servidor)
Convert-PlainPasswordsInConfig
$cfgRecarregado = Read-ConfigData
if ($null -ne $cfgRecarregado) { $global:configData = $cfgRecarregado }

# --- ENVIO DO EMAIL DE BOAS VINDAS NA PRIMEIRA EXECUCAO ---
$fibsStateFile = Join-Path $scriptDir "fibs_state.json"
$fibsState = $null
if (Test-Path $fibsStateFile) {
    $fibsState = Read-JsonStateSafe -Path $fibsStateFile
    if ($null -eq $fibsState) {
        Log-Message "Auto-reparo: fibs_state.json estava corrompido (queda de energia) e foi reconstruido automaticamente."
        $fibsState = (New-Object PSObject -Property @{ WelcomeEmailSent = $true; LastUpdateCheck = "" })
        try { Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $fibsStateFile -Data $fibsState -Depth 5 } } catch {}
    }
}
if ($null -eq $fibsState) {
    $fibsState = (New-Object PSObject -Property @{ WelcomeEmailSent = $false; LastUpdateCheck = "" })
}
if (-not $fibsState.WelcomeEmailSent -and $null -ne $global:configData.Preferences) {
    $p = $global:configData.Preferences
    $ultimaTentativa = if ($null -ne $fibsState.PSObject.Properties["WelcomeEmailLastAttempt"]) { $fibsState.WelcomeEmailLastAttempt } else { $null }
    # Com o SMTP fora do ar, tenta de novo no maximo 1 vez por dia (nao atrasa cada rotina)
    if (-not [string]::IsNullOrWhiteSpace($p.SmtpServer) -and -not [string]::IsNullOrWhiteSpace($p.RecipientEmail) -and -not (Test-WithinCooldown -Timestamp $ultimaTentativa -Hours 24)) {
        Log-Message "Primeira execucao detectada. Enviando e-mail de Boas-Vindas..."
        $global:mailSent = $false
        Send-WelcomeEmail
        if ($global:mailSent) { $fibsState.WelcomeEmailSent = $true }
        $fibsState | Add-Member -MemberType NoteProperty -Name WelcomeEmailLastAttempt -Value (Get-Date).ToString("o") -Force
        try { Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $fibsStateFile -Data $fibsState -Depth 5 } } catch {}
    }
}
# -----------------------------------------------------------

$networkTrackerFile = Join-Path $scriptDir "network_tracker.json"
# Localiza a tarefa pelo nome
$task = $null
foreach ($t in @($global:configData.Tasks)) {
    if ($t.TaskName -eq $TaskName) {
        $task = $t
        break
    }
}

if ($null -eq $task) {
    $errMsg = "ERRO CRITICO: Tarefa '$TaskName' nao configurada no config.json!"
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Tarefa Nao Encontrada ($TaskName)" -BodyDetails $errMsg
    Exit-BackupLock
    exit 1
}

# Verificacao de Tarefa Desativada (Pausada)
if ($null -ne $task.Enabled -and [bool]$task.Enabled -eq $false) {
    Log-Message "AVISO: A tarefa '$TaskName' esta DESATIVADA (Pausada) pelo usuario. Execucao cancelada com seguranca."
    Exit-BackupLock
    exit 0
}

# --- GUARDA ANTI-DUPLICIDADE ---
# A mesma tarefa e disparada por DOIS caminhos no mesmo minuto: o timer do
# MEC_Shield_Service e a tarefa agendada do Windows (FIBS_Backup_<nome>). O lock so
# protege enquanto a primeira ainda roda; quando a rotina termina rapido (bancos
# pequenos), a segunda pegava o lock e refazia o backup inteiro, dobrando o I/O e
# consumindo dois numeros de sequencia -- o que reduzia pela metade a retencao real.
# Execucao manual (-Manual, botao "Backup Agora") nunca e bloqueada.
$lastRunFile = Join-Path $scriptDir "last_run.json"
$dedupeMinutes = 10
if (-not $Manual) {
    try {
        if (Test-Path $lastRunFile) {
            $lastRuns = Read-JsonStateSafe -Path $lastRunFile
            if ($null -eq $lastRuns) {
                Log-Message "Auto-reparo: registro last_run.json estava corrompido (queda de energia) e foi limpo automaticamente."
                try { Invoke-WithMecLock -Name "State" -Script { Save-JsonState -Path $lastRunFile -Data @{} } } catch {}
            }
            $prevProp = if ($null -ne $lastRuns) { $lastRuns.PSObject.Properties[$TaskName] } else { $null }
            $prev = if ($null -ne $prevProp) { "$($prevProp.Value)" } else { $null }
            if (-not [string]::IsNullOrWhiteSpace($prev)) {
                $minutosDesde = ((Get-Date) - [DateTime]::Parse("$prev")).TotalMinutes
                if ($minutosDesde -ge 0 -and $minutosDesde -lt $dedupeMinutes) {
                    Log-Message "DISPARO DUPLICADO IGNORADO: a tarefa '$TaskName' ja concluiu com sucesso ha $([Math]::Round($minutosDesde,1)) minuto(s) (janela de $dedupeMinutes min). Execucao redundante cancelada."
                    Exit-BackupLock
                    exit 0
                }
            }
        }
    } catch {
        Log-Message "Aviso ao ler o registro de ultima execucao: $_"
    }
}

$gbakPath            = $task.GbakPath
$gfixPathConfig      = $task.GfixPath
$dbPath              = $task.DatabasePath
$dbUser              = if ([string]::IsNullOrWhiteSpace($task.DbUser)) { "SYSDBA" } else { $task.DbUser }
$dbPassRaw          = if ([string]::IsNullOrWhiteSpace($task.DbPassword)) { "masterkey" } else { $task.DbPassword }
$dbPassword          = Unprotect-String $dbPassRaw
if ($null -eq $dbPassword) {
    $errMsg = "ERRO DE CONFIGURACAO: a senha do banco (DbPassword) da tarefa '$TaskName' esta criptografada para OUTRO computador (DPAPI) e nao abre neste servidor. Redigite a senha do banco na tarefa pelo MEC Shield."
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Senha do Banco Ilegivel ($TaskName)" -BodyDetails $errMsg
    Exit-BackupLock
    exit 1
}
$fbEnv               = Get-FirebirdEnvironment -User $dbUser -Password $dbPassword
$destinations        = $task.Destinations
$keepBackupsCount    = if ($task.KeepBackupsCount -gt 0) { [int]$task.KeepBackupsCount } else { 30 }
$retryCount          = if ($task.RetryCount -gt 0) { [int]$task.RetryCount } else { 3 }
$retryInterval       = if ($task.RetryIntervalSeconds -gt 0) { [int]$task.RetryIntervalSeconds } else { 30 }
$noGarbageCollection = if ($null -ne $task.NoGarbageCollection) { [bool]$task.NoGarbageCollection } else { $true }
$convertExternal     = if ($null -ne $task.ConvertExternal) { [bool]$task.ConvertExternal } else { $true }
$runGfixSweep        = if ($null -ne $task.RunGfixSweep) { [bool]$task.RunGfixSweep } else { $false }
$runGfixValidate     = if ($null -ne $task.RunGfixValidate) { [bool]$task.RunGfixValidate } else { $false }
$networkConfigFailureReason = ""

# --- FASE 1: AUTO-RECUPERACAO E ESPERA DE PRONTIDAO NO BOOT ---
$maxBootWaitSec = 45
$bootWaited = 0

# 1.1 Garante que o servico Firebird esteja em execucao e configurado para Automatico
$fbServerSrv = Get-Service -Name *firebird* -ErrorAction SilentlyContinue | Where-Object { $_.Name -match "Server" } | Select-Object -First 1
if ($null -ne $fbServerSrv) {
    try { Set-Service -Name $fbServerSrv.Name -StartupType Automatic -ErrorAction SilentlyContinue } catch {}
    if ($fbServerSrv.Status -ne "Running") {
        Log-Message "Servico do Firebird ($($fbServerSrv.Name)) detectado como parado. Iniciando servico..."
        try { Start-Service $fbServerSrv.Name -ErrorAction SilentlyContinue } catch {}
        
        while ($bootWaited -lt $maxBootWaitSec) {
            Start-Sleep -Seconds 3
            $bootWaited += 3
            $currentStatus = (Get-Service $fbServerSrv.Name -ErrorAction SilentlyContinue).Status
            if ($currentStatus -eq "Running") {
                Log-Message "Servico do Firebird iniciado e pronto para conexoes."
                break
            }
        }
    }
}

# 1.2 Valida existencia do gbak.exe
# Se GbakPath vier vazio no config.json, Test-Path $null lancava excecao e abortava
# a rotina antes de chegar na auto-deteccao logo abaixo. Normaliza para string vazia.
if ([string]::IsNullOrWhiteSpace($gbakPath)) { $gbakPath = "" }
if ([string]::IsNullOrWhiteSpace($dbPath))   { $dbPath = "" }
if ($gbakPath -eq "" -or -not (Test-Path $gbakPath)) {
    $autoGbak = Join-Path "C:\Program Files\Firebird\Firebird_2_5\bin" "gbak.exe"
    if (Test-Path $autoGbak) {
        $gbakPath = $autoGbak
    } else {
        $autoGbak86 = Join-Path "C:\Program Files (x86)\Firebird\Firebird_2_5\bin" "gbak.exe"
        if (Test-Path $autoGbak86) { $gbakPath = $autoGbak86 }
    }
}

if ($gbakPath -eq "" -or -not (Test-Path $gbakPath)) {
    $errMsg = "ERRO CRITICO: gbak.exe nao encontrado. Caminho configurado: '$gbakPath'. Tambem nao foi localizado nas pastas padrao do Firebird 2.5."
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo "gbak.exe Nao Encontrado ($TaskName)" -BodyDetails $errMsg
    Exit-BackupLock
    exit 1
}

# 1.3 Aguarda disponibilidade do arquivo do Banco de Dados (com auto-deteccao entre C: e D:)
$dbExists = $false
$dbPathConfigurado = $dbPath
for ($i = 1; $i -le 10; $i++) {
    if ($dbPath -ne "" -and (Test-Path $dbPath)) { $dbExists = $true; break }
    
    # Se o banco nao estiver no caminho configurado, tenta alternar entre C: e D:
    $altPaths = @()
    if ($dbPath -like "C:\*") {
        $altPaths += "D:" + $dbPath.Substring(2)
        $altPaths += "D:\Microtecs\Sismotel\bd\DBSISMOTEL.FDB"
        $altPaths += "D:\Microtecs\Sismotel\bd\SISMOTEL.FDB"
    } elseif ($dbPath -like "D:\*") {
        $altPaths += "C:" + $dbPath.Substring(2)
        $altPaths += "C:\Microtecs\Sismotel\bd\DBSISMOTEL.FDB"
        $altPaths += "C:\Microtecs\Sismotel\bd\SISMOTEL.FDB"
    } else {
        $altPaths += "C:\Microtecs\Sismotel\bd\DBSISMOTEL.FDB"
        $altPaths += "D:\Microtecs\Sismotel\bd\DBSISMOTEL.FDB"
    }

    foreach ($alt in $altPaths) {
        if (Test-Path $alt) {
            Log-Message "Aviso: Banco nao encontrado em '$dbPath', mas localizado com sucesso em: $alt"
            $dbPath = $alt
            $dbExists = $true
            break
        }
    }
    if ($dbExists) { break }

    Log-Message "Aguardando banco de dados ficar acessivel ($i/10): $dbPath ..."
    Start-Sleep -Seconds 3
}

if (-not $dbExists) {
    $errMsg = "ERRO CRITICO: Banco de dados inacessivel em: $dbPath (e alternativos em C: e D:) apos 10 tentativas."
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Banco Inacessivel ($TaskName)" -BodyDetails $errMsg
    Exit-BackupLock
    exit 1
}

$dbSizeMB = [math]::Round(((Get-Item $dbPath).Length / 1MB), 2)
Log-Message "Banco de dados pronto: $dbPath ($dbSizeMB MB)"

# Banco achado FORA do caminho configurado: o backup segue (melhor que nenhum), mas
# a equipe precisa saber -- pode ser uma copia antiga e nao o banco em producao.
if ($dbPath -ne $dbPathConfigurado) {
    $avisoBanco = "O banco configurado ('$dbPathConfigurado') nao foi encontrado. O backup foi feito do arquivo '$dbPath', encontrado automaticamente. Confirme se este e o banco em producao e corrija o caminho na tarefa '$TaskName'."
    Log-Message "ATENCAO: $avisoBanco"
    Send-BackupNotification -Status "AVISO" -SubjectInfo "Banco Fora do Caminho Configurado ($TaskName)" -BodyDetails $avisoBanco -DbPath $dbPath -DbSize "$dbSizeMB"
}

# 3. SHIELD DE PARTICIONAMENTO E I/O: Resolucao de destinos e isolamento de disco temporario
$destList = @()
if ($null -ne $destinations) {
    if ($destinations -is [string]) { $destList = @($destinations) } else { $destList = $destinations }
}

$resolvedDestList = @()
$missingLocalDests = @()
$missingLocalReasons = @{}
# Unidade com letra que so existe na sessao do usuario logado (Google Drive, OneDrive,
# unidade do usuario): o servico nao a enxerga; a copia e feita pela sessao dele.
$userDriveDests = @()
foreach ($dest in $destList) {
    if ([string]::IsNullOrWhiteSpace($dest)) { continue }
    $destTrimmed = $dest.Trim()

    # Traducao automatica de unidade mapeada (ex: Z:\... -> \\servidor\pasta\...) para servicos Windows (SYSTEM)
    $destResolved = Resolve-MappedDrivePath $destTrimmed
    if ($destResolved -ne $destTrimmed) {
        Log-Message "Unidade mapeada detectada: '$destTrimmed' resolvida para caminho UNC: '$destResolved'"
        $destTrimmed = $destResolved
    }

    # Redirecionamento automatico do Google Drive (ex: G:\BKP_SISMOTEL -> G:\My Drive\BKP_SISMOTEL ou G:\Meu Drive\BKP_SISMOTEL)
    $destGDrive = Resolve-GoogleDriveDestinationPath -Path $destTrimmed -DefaultFolder $TaskName
    if ($destGDrive -ne $destTrimmed) {
        Log-Message "Google Drive detectado: '$destTrimmed' ajustado automaticamente para '$destGDrive'"
        Update-GoogleDriveDestinationInConfig -OldPath $destTrimmed -NewPath $destGDrive
        $destTrimmed = $destGDrive
    }

    if ($destTrimmed.StartsWith("\\")) {
        # Destino de rede UNC
        $resolvedDestList += $destTrimmed
    } else {
        # Destino local
        if (Test-IsSystemReservedDrive -Path $destTrimmed) {
            # Nunca some em silencio: vira FALHA do destino e entra no alerta
            $motivoRes = "particao reservada do sistema (rotulo de sistema ou menor que 1 GB)"
            Log-Message "FALHA DE DESTINO: '$destTrimmed' esta numa $motivoRes. Nada foi gravado nela; corrija o destino na tarefa '$TaskName'."
            $missingLocalReasons[$destTrimmed] = $motivoRes
            if (-not ($missingLocalDests -contains $destTrimmed)) { $missingLocalDests += $destTrimmed }
            continue
        }
        $destRoot = [System.IO.Path]::GetPathRoot($destTrimmed)
        if (-not (Test-Path $destRoot) -and (Test-IsSystemAccount)) {
            Log-Message "Unidade '$destRoot' nao aparece para o servico (Google Drive, OneDrive ou unidade do usuario). '$destTrimmed' sera copiado pelo usuario logado."
            if (-not ($userDriveDests -contains $destTrimmed)) { $userDriveDests += $destTrimmed }
        } elseif (-not (Test-Path $destRoot)) {
            $motivoAusente = "a particao/unidade '$destRoot' nao existe neste computador (drive ausente ou inacessivel para a conta SYSTEM)"
            Log-Message "FALHA DE DESTINO: $motivoAusente. Destino '$destTrimmed' registrado como FALHA."
            $missingLocalReasons[$destTrimmed] = $motivoAusente
            if (-not ($missingLocalDests -contains $destTrimmed)) {
                $missingLocalDests += $destTrimmed
            }
        } else {
            $resolvedDestList += $destTrimmed
        }
    }
}
# Com unidade do usuario configurada nao grava a copia extra no C:; se a copia pela
# sessao do usuario falhar, o fail-safe grava a copia de ultima linha.
if ($resolvedDestList.Count -eq 0 -and $userDriveDests.Count -eq 0) {
    if (-not (Test-IsSystemReservedDrive -Path "C:\BKP_SISMOTEL")) {
        $resolvedDestList += "C:\BKP_SISMOTEL"
    }
}
foreach ($d in $resolvedDestList) {
    if (-not $d.StartsWith("\\") -and -not (Test-Path $d)) {
        try { New-Item -ItemType Directory -Path $d -Force -ErrorAction SilentlyContinue | Out-Null } catch {}
    }
}

$tempDir = $null
$dbDrive = [System.IO.Path]::GetPathRoot($dbPath)
$extraTempRoots = @(Get-ExtraLocalTempRoots)

# Exige espaco para o FBK + GZ (1.5x o banco) mais a reserva do disco
# (Get-ProcessingRequiredMB): 5 GB, ou 8 GB no disco do banco.
# Ordem (Select-BackupTempDir): destino local em OUTRO DISCO FISICO -> outra particao
# -> qualquer destino local -> pasta do sistema (se fora do banco) -> outros discos fixos
# -> pasta do sistema -> proprio disco do banco (8 GB reserva). Pastas marcadas como
# suspeitas (leitura instavel nos ultimos 7 dias) so sao usadas se nada mais servir.
$selTemp = Select-BackupTempDir -Destinations $resolvedDestList -DbDrive $dbDrive -DbSizeMB $dbSizeMB -ExtraRoots $extraTempRoots
$tempDir = $selTemp.Dir
$pastasRecusadas = @($selTemp.Recusadas)
if ($selTemp.Criterio -eq "SUSPEITA") {
    Log-Message "Aviso: so a pasta temporaria marcada como suspeita ($tempDir) tem espaco. Usando mesmo assim (melhor que ficar sem backup)."
}
if ($null -ne $tempDir -and $selTemp.SkippedSystemLowSpace -eq $true) {
    $sysRootLog = [System.IO.Path]::GetPathRoot($scriptDir)
    Log-Message "Aviso preventivo: $sysRootLog esta com espaco baixo para temporarios; rotina desviada automaticamente para '$tempDir' ($($selTemp.Criterio)) sem interromper o backup."
    try {
        $allDestsSp = @()
        if ($null -ne $global:configData -and $null -ne $global:configData.Tasks) {
            foreach ($tkSp in @($global:configData.Tasks)) {
                if ($null -ne $tkSp.Destinations) { $allDestsSp += @($tkSp.Destinations) }
            }
        } else { $allDestsSp = @($resolvedDestList) }
        Invoke-LowDiskSpaceCheck -DbPath $dbPath -AllDestinations $allDestsSp -DbSizeMB $dbSizeMB | Out-Null
    } catch {}
}

if ($null -eq $tempDir) {
    # Nenhuma unidade serviu: diz disco por disco quanto tem e quanto precisaria
    $discos = @()
    $vistos = @()
    $todosCands = @($resolvedDestList | Where-Object { -not $_.StartsWith("\\") }) + @($scriptDir) + @($extraTempRoots) + @($dbDrive)
    foreach ($p in $todosCands) {
        if ([string]::IsNullOrWhiteSpace($p)) { continue }
        $r = [System.IO.Path]::GetPathRoot($p)
        if ([string]::IsNullOrWhiteSpace($r) -or ($vistos -contains $r) -or -not (Test-Path $r)) { continue }
        $vistos += $r
        $livreGB = [math]::Round((Get-DriveFreeMB -Path $r) / 1024, 1)
        $precisaGB = [math]::Round((Get-ProcessingRequiredMB -Path $r -DbDrive $dbDrive -DbSizeMB $dbSizeMB -Factor 1.5) / 1024, 1)
        $tipo = if ($r -ieq $dbDrive) { " (disco do banco)" } else { "" }
        $discos += "$r$tipo tem $livreGB GB livres e precisa de $precisaGB GB"
    }
    $recusaTxt = if ($pastasRecusadas.Count -gt 0) { " Pastas que nao aceitaram gravacao: $($pastasRecusadas -join ', ')." } else { "" }
    $errMsg = "ALERTA PREVENTIVO DE SEGURANCA: Espaco em disco insuficiente para gerar o backup com seguranca. $($discos -join '; ').$recusaTxt Regra: 1.5x o banco ($([math]::Round($dbSizeMB * 1.5 / 1024, 1)) GB) + reserva de 5 GB (8 GB no disco do banco). A rotina foi interrompida para proteger o banco Firebird."
    Log-Message $errMsg
    $cardsFalhaSp = ""
    try {
        $spFalha = Test-LowDiskSpaceDanger -DbPath $dbPath -Destinations $resolvedDestList
        $cardsFalhaSp = Get-DiskSpaceCardsHtml -SpaceCheck $spFalha
    } catch {}
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Espaco em Disco Critico ($TaskName)" -BodyDetails $errMsg -DbPath $dbPath -DbSize "$dbSizeMB" -FreeSpaceInfo ($discos -join " | ") -VisualHtml $cardsFalhaSp
    Exit-BackupLock
    exit 1
}

Log-Message "Diretorio temporario de processamento I/O: $tempDir"

# Sobras de rotinas interrompidas (queda de energia, gbak abortado) ocupariam o disco
# para sempre dentro de uma pasta oculta. Com a trava em maos, e seguro limpar.
$pastasTemp = @($tempDir, (Join-Path $scriptDir "temp_backup"))
foreach ($candDest in $resolvedDestList) {
    if (-not $candDest.StartsWith("\") -and -not (Test-IsGoogleDrivePath -Path $candDest)) {
        $pastasTemp += (Join-Path ([System.IO.Path]::GetPathRoot($candDest)) "FIBS_TEMP")
    }
}
foreach ($er in @($extraTempRoots + @($dbDrive))) {
    if (-not [string]::IsNullOrWhiteSpace($er) -and -not $er.StartsWith("\") -and (Test-Path $er)) {
        $pt = Join-Path ([System.IO.Path]::GetPathRoot($er)) "FIBS_TEMP"
        if ($pastasTemp -notcontains $pt) { $pastasTemp += $pt }
    }
}
Clear-StaleBackupTemp -Directories $pastasTemp

try {
    $tempRoot = [System.IO.Path]::GetPathRoot($tempDir)
    $freeSpaceMB = Get-DriveFreeMB -Path $tempRoot
    $minRequiredMB = Get-ProcessingRequiredMB -Path $tempRoot -DbDrive $dbDrive -DbSizeMB $dbSizeMB -Factor 1.5
    Log-Message "Espaco livre na unidade de processamento ($tempRoot): $freeSpaceMB MB (Minimo seguro exigido: $minRequiredMB MB)"
} catch {
    Log-Message "Aviso ao verificar espaco em disco: $_"
}

# --- FASE 2: GFIX (OPCIONAL - DESATIVADO POR PADRAO EM ROTINAS HORARIAS) ---
if ($runGfixSweep -or $runGfixValidate) {
    $gfixPath = if (-not [string]::IsNullOrWhiteSpace($gfixPathConfig) -and (Test-Path $gfixPathConfig)) {
        $gfixPathConfig
    } else {
        Join-Path (Split-Path $gbakPath -Parent) "gfix.exe"
    }

    if (Test-Path $gfixPath) {
        if ($runGfixSweep) {
            Log-Message "Executando gfix.exe (-sweep) conforme configurado..."
            try {
                $r = Invoke-ExternalTool -FilePath $gfixPath -Arguments "-sweep `"localhost:$dbPath`"" -Environment $fbEnv -TimeoutMs 300000
                if ($r.TimedOut) {
                    Log-Message "Aviso: gfix -sweep atingiu timeout de 5 minutos."
                } elseif ($r.ExitCode -eq 0) {
                    Log-Message "gfix -sweep concluido com sucesso."
                } else {
                    Log-Message "Aviso: gfix -sweep retornou codigo $($r.ExitCode): $($r.StdErr)$($r.StdOut)"
                }
            } catch {
                Log-Message "Aviso ao rodar gfix sweep: $_"
            }
        }

        if ($runGfixValidate) {
            Log-Message "Executando gfix.exe (-v) para verificacao de integridade..."
            try {
                $r = Invoke-ExternalTool -FilePath $gfixPath -Arguments "-v `"localhost:$dbPath`"" -Environment $fbEnv -TimeoutMs 300000
                if ($r.TimedOut) {
                    Log-Message "Aviso: gfix validacao atingiu timeout."
                } elseif ($r.ExitCode -eq 0 -and [string]::IsNullOrWhiteSpace("$($r.StdErr)$($r.StdOut)")) {
                    Log-Message "gfix -v validacao concluida sem erros."
                } else {
                    Log-Message "Aviso: gfix validacao reportou possiveis anomalias (codigo $($r.ExitCode)): $($r.StdErr)$($r.StdOut)"
                }
            } catch {
                Log-Message "Aviso ao rodar gfix validacao: $_"
            }
        }
    }
}

# --- FASE 3: GBAK (BACKUP CONSISTENTE ONLINE - BLINDAGEM PRODUCAO) ---
$basePrefix = if (-not [string]::IsNullOrWhiteSpace($task.BackupFilePrefix)) {
    $task.BackupFilePrefix
} elseif ($TaskName -like "*EXTERNO*") {
    "BKP_EXTERNO"
} else {
    "BKP_SISMOTEL"
}

$seqFile = Join-Path $scriptDir "backup_sequence.json"
$confSeq = if ($null -ne $task.NextSequenceNumber -and $task.NextSequenceNumber -ge 0) { [int]$task.NextSequenceNumber } else { 0 }
$seqNetUser = if (-not [string]::IsNullOrWhiteSpace($task.NetworkUser)) { Unprotect-String $task.NetworkUser } else { "" }
$seqNetPass = if (-not [string]::IsNullOrWhiteSpace($task.NetworkPassword)) { Unprotect-String $task.NetworkPassword } else { "" }
$seqNumber = Get-NextBackupSequenceNumber -Prefix $basePrefix -DestinationPaths $resolvedDestList -ConfiguredNextNumber $confSeq -SequenceFilePath $seqFile -NetworkUser "$seqNetUser" -NetworkPassword "$seqNetPass"
$seqStr = "{0:D4}" -f $seqNumber

# Rodadas completas (gbak + compactacao + conferencia). A 2a so acontece se a 1a
# falhar na integridade (SRVCC 11/10/2026: leitura instavel de SSD/RAM). O laco fecha
# logo antes da FASE 5.
$rodadaMax = 2
$avisoHwPendente = ""
$hwSmartFail = $false
$rodada1Temp = ""
$rodada1Falha = ""
$rodada1Instavel = $false
$rodada1Diag = ""
$gbakExcludedRoots = @()
for ($rodada = 1; $rodada -le $rodadaMax; $rodada++) {
if ($rodada -gt 1) {
    Log-Message "=== RODADA $rodada de $rodadaMax (gbak novo) | Diretorio temporario de processamento I/O: $tempDir ==="
}

$tempFbk    = Join-Path $tempDir "$basePrefix-$seqStr.fbk"
$tempGz    = Join-Path $tempDir "$basePrefix-$seqStr.GZ"
$gbakLog    = Join-Path $tempDir "gbak_$($TaskName)_log.txt"

# Argumentos GBAK: -b (backup online), -t (transportavel), -g (SEM coleta de lixo / nao trava tabelas ativas)
# Usuario/senha vao por ISC_USER/ISC_PASSWORD (variaveis de ambiente do processo
# filho), nunca na linha de comando.
$gbakArgs = "-b -t"
if ($noGarbageCollection) { $gbakArgs += " -g" }
if ($convertExternal)    { $gbakArgs += " -co" }
$gbakArgs += " -y `"$gbakLog`""
$gbakArgs += " `"localhost:$dbPath`" `"$tempFbk`""

$global:gbakTimer.Restart()
Log-Message "Executando gbak.exe (Backup Online Seguro em Prioridade Baixa)..."

$gbakSuccess = $false
$gbakError = ""
$gbakTailVerbose = ""
for ($attempt = 1; $attempt -le $retryCount; $attempt++) {
    try {
        if (Test-Path $tempFbk) { Remove-Item $tempFbk -Force -ErrorAction SilentlyContinue }
        if (Test-Path $gbakLog) { Remove-Item $gbakLog -Force -ErrorAction SilentlyContinue }

        # Na 1a tentativa roda sem -v (zero I/O extra de log em 99,9% dos backups).
        # Se a 1a tentativa falhar, ativa -v na retentativa para descobrir em qual
        # tabela/objeto do banco o gbak parou.
        $gbakArgsRun = if ($attempt -gt 1 -or $retryCount -le 1) { "-b -t -v" + $gbakArgs.Substring(5) } else { $gbakArgs }

        # Timeout de 2 horas (7200000 ms)
        $r = Invoke-ExternalTool -FilePath $gbakPath -Arguments $gbakArgsRun -Environment $fbEnv -TimeoutMs 7200000
        if ($r.TimedOut) {
            $gbakError = "gbak excedeu o limite de 2 horas e foi finalizado."
            Log-Message "Tentativa $attempt falhou: $gbakError"
        } elseif ($r.ExitCode -eq 0 -and (Test-Path $tempFbk)) {
            $gbakSuccess = $true
            $global:gbakTimer.Stop()
            $fbkSizeMB = [math]::Round(((Get-Item $tempFbk).Length / 1MB), 2)
            $gbakElapsedStr = Format-DurationText $global:gbakTimer.Elapsed
            Log-Message "gbak.exe concluido com sucesso! Arquivo FBK gerado ($fbkSizeMB MB) em $gbakElapsedStr."
            break
        } else {
            $gbakError = "$($r.StdErr)".Trim()
            if (Test-Path $gbakLog) {
                $ultimasLinhas = @(Get-Content $gbakLog -ErrorAction SilentlyContinue | Select-Object -Last 25)
                if ($ultimasLinhas.Count -gt 0) {
                    $gbakTailVerbose = ($ultimasLinhas -join "`n")
                    $gbakError = (($ultimasLinhas | Select-Object -Last 8) -join "`n") + "`n" + $gbakError
                }
            }
            if ([string]::IsNullOrWhiteSpace($gbakError)) { $gbakError = "Sem detalhes no log." }
            Log-Message "Tentativa $attempt falhou. Codigo: $($r.ExitCode). Erro: $gbakError"
        }
    } catch {
        $gbakError = "$_"
        Log-Message "Excecao ao rodar gbak na tentativa ${attempt}: $_"
    }

    if ($attempt -lt $retryCount) {
        if (Test-GbakTempDirError -ErrorText $gbakError) {
            if (Test-Path $tempFbk) { Remove-Item $tempFbk -Force -ErrorAction SilentlyContinue }
            if (Test-Path $gbakLog) { Remove-Item $gbakLog -Force -ErrorAction SilentlyContinue }
            $oldTempDir = $tempDir
            $oldRoot = [System.IO.Path]::GetPathRoot($oldTempDir)
            Add-SuspectTempDir -Path $oldTempDir -Days 7 -Motivo $gbakError
            $sysRoot = [System.IO.Path]::GetPathRoot($scriptDir)
            if (-not [string]::IsNullOrWhiteSpace($oldRoot) -and ($oldRoot -ine $sysRoot) -and ($gbakExcludedRoots -notcontains $oldRoot)) {
                $gbakExcludedRoots += $oldRoot
            }
            $altGbakTemp = Select-BackupTempDir -Destinations $resolvedDestList -DbDrive $dbDrive -DbSizeMB $dbSizeMB -ExcludeRoots $gbakExcludedRoots -ExtraRoots $extraTempRoots
            if ($null -ne $altGbakTemp.Dir -and $altGbakTemp.Dir -ine $oldTempDir) {
                $tempDir = $altGbakTemp.Dir
                $tempFbk = Join-Path $tempDir "$basePrefix-$seqStr.fbk"
                $tempGz  = Join-Path $tempDir "$basePrefix-$seqStr.GZ"
                $gbakLog = Join-Path $tempDir "gbak_$($TaskName)_log.txt"
                $gbakArgs = "-b -t"
                if ($noGarbageCollection) { $gbakArgs += " -g" }
                if ($convertExternal)    { $gbakArgs += " -co" }
                $gbakArgs += " -y `"$gbakLog`""
                $gbakArgs += " `"localhost:$dbPath`" `"$tempFbk`""
                Log-Message "Failover automatico de pasta temporaria: '$oldTempDir' recusou a gravacao do gbak. Alternando para '$tempDir' na tentativa $($attempt + 1)..."
            }
        }
        Log-Message "Aguardando $retryInterval segundos antes de retentar..."
        Start-Sleep -Seconds $retryInterval
    }
}

if (-not $gbakSuccess) {
    $diagRaioX = Invoke-GbakFailureDiagnostic -DbPath $dbPath -GbakPath $gbakPath -FbEnv $fbEnv -GbakErrorText "$gbakTailVerbose`n$gbakError" -TempDir $tempDir
    if (-not [string]::IsNullOrWhiteSpace($diagRaioX)) {
        foreach ($dl in ($diagRaioX -split "`r?`n")) {
            if (-not [string]::IsNullOrWhiteSpace($dl)) { Log-Message $dl }
        }
    }
    $errMsg = "ERRO CRITICO: Falha no gbak em todas as $retryCount tentativas. Backup abortado. Detalhes: $gbakError"
    if (-not [string]::IsNullOrWhiteSpace($diagRaioX)) {
        $errMsg += "`n`n$diagRaioX"
    }
    Log-Message $errMsg
    # FBK parcial (gbak abortado/morto) nao pode ficar ocupando o disco
    if (Test-Path $tempFbk) { Remove-Item $tempFbk -Force -ErrorAction SilentlyContinue }
    if (Test-Path $gbakLog) { Remove-Item $gbakLog -Force -ErrorAction SilentlyContinue }
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Falha no GBAK ($TaskName)" -BodyDetails $errMsg -DbPath $dbPath -DbSize "$dbSizeMB"

    # Se a tarefa for externa, avaliar e alertar se a contingencia externa esta atrasada
    $isExternalTask = ($TaskName -match "EXTERN" -or $TaskName -eq "BKP_EXTERNO")
    if ($isExternalTask) {
        Test-ExternalDestinationsHealth -TaskName $TaskName -Destinations $resolvedDestList -FailureReason "Falha no gbak.exe (Erro no banco de dados Firebird)" -AllowDisconnect
    }
    Exit-BackupLock
    exit 1
}

# --- FASE 4: COMPACTACAO DIRETA FBK -> GZ (PRIORIDADE BAIXA) ---
$global:zipTimer.Restart()

# Impressao digital do .fbk ANTES de compactar. E contra ela que o GZ sera conferido,
# e por isso o .fbk so pode ser apagado depois que a conferencia passar.
$fbkEntryName = Split-Path $tempFbk -Leaf
$fbkSizeBytes = (Get-Item $tempFbk).Length
Log-Message "Calculando impressao digital SHA-256 do backup de origem..."
$fbkSha = Get-Sha256OfFile -Path $tempFbk
if ([string]::IsNullOrWhiteSpace($fbkSha)) {
    $errMsg = "ERRO CRITICO: nao foi possivel calcular o SHA-256 do arquivo .fbk gerado ($tempFbk). Backup abortado para nao distribuir arquivo nao verificavel."
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Falha na Verificacao de Integridade ($TaskName)" -BodyDetails $errMsg -DbPath $dbPath -DbSize "$dbSizeMB"
    if (Test-Path $tempFbk) { Remove-Item $tempFbk -Force -ErrorAction SilentlyContinue }
    Exit-BackupLock
    exit 1
}
Log-Message "Origem: $fbkEntryName | $([math]::Round($fbkSizeBytes/1MB,2)) MB | SHA-256 $($fbkSha.Substring(0,16))..."

Log-Message "Compactando backup para arquivo .GZ (Compressao Maxima em Prioridade Baixa)..."
$gzSizeMB = 0
$zipSha = $null
$maxCompAttempts = 2
$compSuccessFinal = $false
$lastCompError = ""
$lastCompMethod = ""
$origemInstavel = $false
$diagOrigem = ""

for ($compAttempt = 1; $compAttempt -le $maxCompAttempts; $compAttempt++) {
    try {
        if (Test-Path $tempGz) { Remove-Item $tempGz -Force -ErrorAction SilentlyContinue }

        # 1a tentativa: 7-Zip da pasta do sistema (se houver), senao .NET.
        # 2a tentativa: o OUTRO compactador, para nao repetir um defeito que seja do
        # proprio compactador desta maquina (SRVCC, banco > 2 GB).
        $metodoPedido = "AUTO"
        if ($compAttempt -gt 1) {
            if ($lastCompMethod -eq "7ZIP") { $metodoPedido = "DOTNET" }
            elseif ($lastCompMethod -eq "DOTNET" -and $null -ne (Find-7zExe)) { $metodoPedido = "7ZIP" }
        }
        $lastCompMethod = New-BackupGzArchive -FbkPath $tempFbk -GzPath $tempGz -Method $metodoPedido
        if ([string]::IsNullOrEmpty($lastCompMethod)) {
            # 7-Zip nao gerou nesta tentativa: volta ao .NET
            $lastCompMethod = New-BackupGzArchive -FbkPath $tempFbk -GzPath $tempGz -Method "DOTNET"
        }
        $compressionSuccess = -not [string]::IsNullOrEmpty($lastCompMethod)

        if ($compressionSuccess -and (Test-Path $tempGz) -and ((Get-Item $tempGz).Length -gt 0)) {
            $gzSizeMB = [math]::Round(((Get-Item $tempGz).Length / 1MB), 2)

            # PORTAO DE INTEGRIDADE: le o GZ de volta e confere o conteudo contra o .fbk.
            # So passando daqui o .fbk original pode ser descartado.
            Log-Message "Verificando integridade do GZ gerado (releitura + SHA-256)..."
            $verif = Invoke-BackupGzIntegrityGate -GzPath $tempGz -FbkPath $tempFbk -EntryName $fbkEntryName -Size $fbkSizeBytes -Sha $fbkSha

            if (-not $verif.Ok) {
                if ($verif.SourceUnstable) { $origemInstavel = $true }
                if (-not [string]::IsNullOrEmpty($verif.Detail)) { $diagOrigem = $verif.Detail }
                throw "GZ GERADO ESTA CORROMPIDO. $($verif.Reason) [compactador: $lastCompMethod]"
            }
            Log-Message "Integridade do GZ CONFIRMADA: $($verif.Reason) [compactador: $lastCompMethod]"

            # Impressao digital do proprio GZ, usada para conferir cada copia nos destinos
            $zipSha = Get-Sha256OfFile -Path $tempGz
            if ([string]::IsNullOrWhiteSpace($zipSha)) { throw "Nao foi possivel calcular o SHA-256 do GZ verificado." }

            $global:zipTimer.Stop()
            $zipElapsedStr = Format-DurationText $global:zipTimer.Elapsed
            Log-Message "Arquivo GZ gerado e verificado: $tempGz ($gzSizeMB MB) em $zipElapsedStr | SHA-256 $($zipSha.Substring(0,16))..."

            # Agora sim e seguro remover o FBK bruto para poupar espaco em disco
            Remove-Item $tempFbk -Force -ErrorAction SilentlyContinue
            $compSuccessFinal = $true
            break
        } else {
            throw "Arquivo GZ nao foi gerado corretamente ou esta vazio."
        }
    } catch {
        $lastCompError = "$_"
        if ($origemInstavel) {
            # O proprio .fbk mudou entre leituras: outro compactador conferido contra a
            # mesma impressao digital nao resolve. A rodada e refeita do zero (gbak novo).
            Log-Message "Aviso: Tentativa $compAttempt falhou com LEITURA INSTAVEL da origem. Nao adianta trocar de compactador: a rodada sera refeita do zero."
            break
        }
        if ($compAttempt -lt $maxCompAttempts) {
            Log-Message "Aviso: Tentativa $compAttempt de compactacao/verificacao falhou ($lastCompError). Aguardando 5s para retentar..."
            if (Test-Path $tempGz) { Remove-Item $tempGz -Force -ErrorAction SilentlyContinue }
            Start-Sleep -Seconds 5
            [System.GC]::Collect()
        }
    }
}

if (-not $compSuccessFinal) {
    # Ultima rodada: antes de limpar, guarda o GZ como copia NAO conferida (ultimo
    # recurso para o dia em que nenhum backup valido restaurar).
    $copiaNaoConferida = ""
    if ($rodada -ge $rodadaMax) {
        $copiaNaoConferida = Save-UnverifiedBackupCopy -GzPath $tempGz -Prefix $basePrefix -Seq $seqStr -Destinations $resolvedDestList
        if ($copiaNaoConferida) { Log-Message "Copia NAO conferida (ultimo recurso) guardada em: $copiaNaoConferida. Ela NAO conta como backup valido." }
    }
    if (Test-Path $tempFbk) { Remove-Item $tempFbk -Force -ErrorAction SilentlyContinue }
    if (Test-Path $tempGz) { Remove-Item $tempGz -Force -ErrorAction SilentlyContinue }
    if (Test-Path $gbakLog) { Remove-Item $gbakLog -Force -ErrorAction SilentlyContinue }

    if ($rodada -lt $rodadaMax) {
        # SRVCC 11/10/2026: falha esporadica de leitura (SSD/RAM). Uma rodada nova, de
        # preferencia em outro disco/particao, normalmente passa. Sem e-mail ainda.
        $rodada1Temp = $tempDir
        $rodada1Falha = $lastCompError
        $rodada1Instavel = $origemInstavel
        $rodada1Diag = $diagOrigem
        Log-Message "RODADA $rodada de $rodadaMax falhou na integridade ($lastCompError). Refazendo a rodada completa (gbak + compactacao) para nao ficar sem backup..."
        $excludeRodada2 = @($gbakExcludedRoots + [System.IO.Path]::GetPathRoot($tempDir)) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
        $alt = Select-BackupTempDir -Destinations $resolvedDestList -DbDrive $dbDrive -DbSizeMB $dbSizeMB -ExcludeRoots $excludeRodada2 -ExtraRoots $extraTempRoots
        if ($null -ne $alt.Dir) {
            $tempDir = $alt.Dir
            Log-Message "Rodada $($rodada + 1): usando pasta temporaria alternativa em outro disco/particao: $tempDir"
        } else {
            Log-Message "Rodada $($rodada + 1): nenhuma outra pasta temporaria com espaco; refazendo em $tempDir"
        }
        continue
    }

    $errMsg = "ERRO na compactacao do GZ: $lastCompError"
    if ($origemInstavel -or $rodada1Instavel) {
        $errMsg = "LEITURA INSTAVEL DO DISCO/MEMORIA DO SERVIDOR. $errMsg"
    }
    if ($rodadaMax -gt 1) {
        $pastasUsadas = @($rodada1Temp, $tempDir) | Where-Object { -not [string]::IsNullOrWhiteSpace($_) } | Select-Object -Unique
        $errMsg += "`nRodadas completas (gbak + compactacao): $rodadaMax | pastas temporarias: $($pastasUsadas -join ', ')"
    }
    if (-not [string]::IsNullOrEmpty($rodada1Diag)) { $errMsg += "`nRodada 1: $rodada1Diag" }
    if (-not [string]::IsNullOrEmpty($diagOrigem)) { $errMsg += "`nRodada ${rodada}: $diagOrigem" }
    if ($copiaNaoConferida) { $errMsg += "`nCOPIA NAO CONFERIDA (ultimo recurso, use so se nenhum backup valido restaurar): $copiaNaoConferida" }
    $saudeDiscos = Get-StorageHealthReport -Paths @($rodada1Temp, $tempDir, $dbPath)
    $errMsg += "`n`nSAUDE DO ARMAZENAMENTO:`n$saudeDiscos"
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo "Falha na Compactacao ($TaskName)" -BodyDetails $errMsg -DbPath $dbPath -DbSize "$dbSizeMB" -UnverifiedCopy $copiaNaoConferida
    Exit-BackupLock
    exit 1
}

if ($rodada -gt 1) {
    # Backup salvo na 2a rodada: registra a pasta suspeita (as proximas rotinas usam
    # outra por 7 dias). O aviso de hardware so sai DEPOIS que o backup estiver gravado
    # nos destinos (fim da rotina), seguindo a escada de avisos (v2.2.61).
    if (-not [string]::IsNullOrWhiteSpace($rodada1Temp) -and $rodada1Temp -ne $tempDir) {
        Add-SuspectTempDir -Path $rodada1Temp -Days 7 -Motivo $rodada1Falha
        Log-Message "Pasta temporaria '$rodada1Temp' marcada como suspeita por 7 dias: as proximas rotinas usam outra pasta."
    }
    $avisoHw = if ($rodada1Instavel) { "LEITURA INSTAVEL DO DISCO/MEMORIA DO SERVIDOR." } else { "Falha de integridade contornada." }
    $avisoHw += " O backup foi SALVO e CONFERIDO na rodada $rodada (pasta $tempDir), mas a rodada 1 (pasta $rodada1Temp) falhou: $rodada1Falha"
    if (-not [string]::IsNullOrEmpty($rodada1Diag)) { $avisoHw += "`nDiagnostico da rodada 1: $rodada1Diag" }
    $avisoHw += "`n`nSAUDE DO ARMAZENAMENTO:`n$(Get-StorageHealthReport -Paths @($rodada1Temp, $tempDir, $dbPath))"
    Log-Message $avisoHw
    $avisoHwPendente = $avisoHw
    $hwSmartFail = Test-AnySmartFailure -Paths @($rodada1Temp, $tempDir, $dbPath)
}
break
}

# --- FASE 5: DISTRIBUICAO PARA DESTINOS E EXPURGO AUTOMATICO ---
$fileName = Split-Path $tempGz -Leaf
$localSuccessList = @()
$networkSuccessList = @()
$failedDestinations = @($missingLocalDests)
$destinationFailureReasons = $missingLocalReasons
# Todos os destinos configurados da tarefa (ja traduzidos para UNC quando mapeados)
$allDestinations = @($resolvedDestList) + @($userDriveDests) + @($missingLocalDests)

foreach ($destTrimmed in $resolvedDestList) {
    # Motivo de falha pertence somente a este destino. Nunca reutilizar uma falha
    # de autenticacao para decidir se o proximo UNC deve ou nao ser tentado.
    $destinationFailureReason = ""
    $isNetwork = $destTrimmed.StartsWith("\\")
    $destTypeTag = if ($isNetwork) { "[REDE UNC]" } else { "[LOCAL]" }
    $finalPath = $null
    Log-Message "Gravando backup GZ no destino $($destTypeTag) - $destTrimmed"

    # Destino de rede como SYSTEM: o acesso e escolhido sozinho, na ordem
    #   1. conta do servidor, sem senha (dominio com a pasta liberada para o servidor);
    #   2. usuario e senha de rede da tarefa (login "so para a rede", ver Enter-NetworkCredential);
    #   3. usuario logado no servidor (Copy-ViaLoggedOnUser, mais abaixo).
    # O primeiro que gravar e conferir o SHA-256 vale; o log diz qual foi usado.
    $modosAcesso = @("DIRETO")
    $netUser = $null; $netPass = $null
    $portaSmbOk = $false
    if ($isNetwork -and (Test-IsSystemAccount)) {
        $netUser = if (-not [string]::IsNullOrWhiteSpace($task.NetworkUser)) { Unprotect-String $task.NetworkUser } else { $null }
        $netPass = if (-not [string]::IsNullOrWhiteSpace($task.NetworkPassword)) { Unprotect-String $task.NetworkPassword } else { "" }
        if (-not [string]::IsNullOrWhiteSpace($netUser)) {
            $modosAcesso += "SENHA"
            try {
                if ($netUser -notmatch '[\\@]') {
                    $csDom = Get-WmiObject Win32_ComputerSystem -ErrorAction SilentlyContinue
                    if ($null -ne $csDom -and $csDom.PartOfDomain -and -not [string]::IsNullOrWhiteSpace($csDom.Domain)) {
                        $domCurto = ($csDom.Domain -split '\.')[0]
                        if (-not [string]::IsNullOrWhiteSpace($domCurto)) {
                            $modosAcesso += "SENHA_DOMINIO:$domCurto"
                        }
                    }
                }
            } catch {}
        }
        $portaSmbOk = Test-SmbPort -UNCPath $destTrimmed
        if (-not $portaSmbOk) {
            Log-Message "Rede: o terminal de '$destTrimmed' nao respondeu na porta 445 em 2 s (desligado, fora da rede ou firewall). Tentando mesmo assim."
        }
    }

    $destSuccess = $false
    $semPermissaoLocal = $false
    foreach ($modoAcesso in $modosAcesso) {
    if ($destSuccess) { break }
    $netSession = $null
    $acessoNegado = $false
    if ($modoAcesso -like "SENHA*") {
        $userParaTentar = $netUser
        if ($modoAcesso -like "SENHA_DOMINIO:*") {
            $domPref = $modoAcesso.Substring("SENHA_DOMINIO:".Length)
            $userParaTentar = "$domPref\$netUser"
        }
        $netSession = Enter-NetworkCredential -UNCPath $destTrimmed -User $userParaTentar -Password $netPass
        if (-not $netSession.Ok) {
            Log-Message "Rede: login de rede como '$userParaTentar' nao foi aberto: $($netSession.Error)"
            continue
        }
        Log-Message "Rede: a conta do servidor nao gravou em '$destTrimmed'. Tentando com o usuario de rede '$($netSession.Account)'..."
        $destinationFailureReason = ""
    }
    try {
    for ($attempt = 1; $attempt -le $retryCount; $attempt++) {
        try {


            # Normalizacao e limpeza do caminho de destino
            $destClean = $destTrimmed.Trim().Trim('"', "'").TrimEnd('\', '/')
            $fileNameClean = (Split-Path $tempGz -Leaf).Trim().Trim('"', "'")
            $finalPath = "$destClean\$fileNameClean"

            # Cria a pasta caso nao exista (com protecao contra "The path is not of a legal form" em compartilhamento UNC)
            if (-not $isNetwork) {
                if (-not (Test-Path $destClean)) {
                    [System.IO.Directory]::CreateDirectory($destClean) | Out-Null
                }
            } else {
                $uncParts = $destClean.TrimStart('\').Split('\')
                if ($uncParts.Length -le 2) {
                    # Trata-se de \\servidor\compartilhamento raiz
                    if (-not (Test-Path $destClean)) {
                        $erroRaiz = New-UncRootError -Root $destClean -PortaSmbOk $portaSmbOk
                        if ($null -ne $erroRaiz) { throw $erroRaiz }
                    }
                } else {
                    # Trata-se de \\servidor\compartilhamento\subpasta ou \\servidor\c$\subpasta
                    $uncRoot = "\\$($uncParts[0])\$($uncParts[1])"
                    if (-not (Test-Path $uncRoot)) {
                        $erroRaiz = New-UncRootError -Root $uncRoot -PortaSmbOk $portaSmbOk
                        if ($null -ne $erroRaiz) { throw $erroRaiz }
                    }
                    if (-not (Test-Path $destClean)) {
                        try {
                            [System.IO.Directory]::CreateDirectory($destClean) | Out-Null
                        } catch {
                            throw "Nao foi possivel criar a subpasta em '$destClean': $_"
                        }
                    }
                }
            }

            # PROTECAO DE DISCO: abre espaco (remove os backups mais antigos do prefixo,
            # preservando os 3 mais recentes) ou desiste da copia, sem nunca zerar o disco.
            $srcLen = (Get-Item $tempGz).Length
            if (-not $isNetwork) {
                $destIsDbDrive = ([System.IO.Path]::GetPathRoot($destClean) -eq $dbDrive)
                $guard = Invoke-DestinationSpaceGuard -Directory $destClean -Prefix $basePrefix -IncomingMB ($srcLen / 1MB) -IsDbDrive $destIsDbDrive
                if (-not $guard.Ok) {
                    $destinationFailureReason = $guard.Message
                    Log-Message "PROTECAO DE DISCO: $($guard.Message)"
                    break
                }
            }

            # Copia o arquivo .GZ para o destino
            Copy-Item -Path $tempGz -Destination $finalPath -Force -ErrorAction Stop

            if (-not (Test-Path $finalPath)) { throw "Arquivo de destino nao foi gravado." }

            # CONFERENCIA DA COPIA: tamanho e SHA-256 contra o GZ de origem ja verificado.
            # Uma copia truncada ou com bits trocados (queda de rede, disco com defeito)
            # tem tamanho > 0 e passaria na checagem antiga; aqui ela e reprovada e a
            # tentativa e refeita, sem nunca chegar na politica de retencao.
            $destLen = (Get-Item $finalPath).Length
            if ($destLen -ne $srcLen) {
                throw "Copia incompleta em '$finalPath': $destLen bytes gravados de $srcLen esperados."
            }

            Log-Message "Conferindo integridade da copia gravada em $destTrimmed ..."
            $destSha = Get-Sha256OfFile -Path $finalPath
            if ([string]::IsNullOrWhiteSpace($destSha)) {
                throw "Nao foi possivel ler de volta a copia em '$finalPath' para conferencia."
            }
            if ($destSha -ne $zipSha) {
                throw "COPIA CORROMPIDA em '$finalPath': SHA-256 nao confere com a origem (arquivo chegou alterado)."
            }

            $destSuccess = $true
            if ($isNetwork) {
                $networkSuccessList += $finalPath
            } else {
                $localSuccessList += $finalPath
            }
            Log-Message "Backup GZ gravado e CONFERIDO em: $finalPath (SHA-256 identico a origem)"

            # Politica de Retencao (Expurgo dos mais antigos por tarefa / prefixo)
            $maxInDest = Get-MaxBackupNumberInFolder -Directory $destClean -Prefix $basePrefix
            if ($maxInDest -gt $seqNumber) {
                Log-Message "Auto-reparo de sequencia em '$destClean': maior numeracao encontrada na pasta ($($maxInDest.ToString('0000'))) supera a atual ($($seqNumber.ToString('0000'))). Ajustando proxima sequencia."
                $seqNumber = $maxInDest
            }
            Invoke-RetentionPolicy -Directory $destClean -Prefix $basePrefix -Keep $keepBackupsCount
            break
        } catch {
            Log-Message "Tentativa $attempt de copia para '$destTrimmed' falhou: $_"
            if ($modoAcesso -like "SENHA*" -and (Test-IsNetworkLogonFailure $_)) {
                $destinationFailureReason = "o terminal recusou o usuario de rede '$($netSession.Account)': $(Get-NetworkLoginHint -Code 1326)"
            }
            if ([string]::IsNullOrWhiteSpace($destinationFailureReason)) { $destinationFailureReason = "$_" }
            # Servico sem permissao na pasta de rede: repetir nao adianta; passa para o
            # proximo acesso (usuario de rede, depois usuario logado).
            $semPermissao = ($isNetwork -and (Test-IsSystemAccount) -and ((Test-IsAccessDeniedError $_) -or (Test-IsNetworkLogonFailure $_)))
            $acessoNegado = $semPermissao
            $semPermissaoLocal = (-not $isNetwork -and (Test-IsSystemAccount) -and ((Test-IsAccessDeniedError $_) -or ("$_" -match "Could not find file|Nao foi possivel localizar o arquivo|nao pode encontrar")))
            # Nao deixar arquivo reprovado na pasta: ele seria contado como "backup
            # existente" pelo monitor e pela numeracao sequencial, mascarando a falha.
            try {
                if (-not [string]::IsNullOrWhiteSpace($finalPath) -and (Test-Path $finalPath)) {
                    Remove-Item $finalPath -Force -ErrorAction SilentlyContinue
                    Log-Message "Copia reprovada removida do destino para nao mascarar a falha: $finalPath"
                }
            } catch {}
            if ($semPermissao -or $semPermissaoLocal) { break }
        }

        if ($attempt -lt $retryCount) {
            Start-Sleep -Seconds $retryInterval
        }
    }
    } finally {
        Exit-NetworkCredential $netSession
    }
    if ($destSuccess -and $modoAcesso -like "SENHA*") {
        Log-Message "Rede: '$destTrimmed' gravado com o usuario de rede '$($netSession.Account)' (funciona com o servidor bloqueado, sem ninguem logado)."
    }
    # Terminal desligado ou fora da rede: trocar de conta nao adianta.
    if (-not $destSuccess -and -not $acessoNegado) { break }
    }

    # O servico nao conseguiu gravar na pasta de rede: a copia e feita pelo usuario logado
    # no servidor, com o mesmo acesso do Explorer (como o FIBS original fazia).
    if (-not $destSuccess -and $isNetwork -and (Test-IsSystemAccount)) {
        Log-Message "Rede: o servico nao gravou em '$destTrimmed'. Copiando pelo usuario logado no servidor..."
        $viaUser = Copy-ViaLoggedOnUser -DestDir ($destTrimmed.Trim().TrimEnd('\', '/')) -SourceFile $tempGz -Prefix $basePrefix -Keep $keepBackupsCount -ExpectedSha $zipSha
        if ($viaUser.Ok) {
            $destSuccess = $true
            $networkSuccessList += $viaUser.FinalPath
            Log-Message "Backup GZ gravado e CONFERIDO em: $($viaUser.FinalPath) pelo usuario logado $($viaUser.User) (SHA-256 identico a origem; $($viaUser.Removed) backup(s) antigo(s) removido(s) pela retencao)"
        } else {
            # Mantem o motivo do servico (terminal fora do ar, senha recusada...) junto com o do
            # usuario logado: antes o segundo apagava o primeiro e o e-mail dizia "sem permissao"
            # mesmo com o terminal desligado.
            $motivoServico = if ([string]::IsNullOrWhiteSpace($destinationFailureReason)) { "sem detalhe" } else { $destinationFailureReason }
            $ehDominio = $(try { (Get-WmiObject Win32_ComputerSystem -ErrorAction Stop).PartOfDomain } catch { $false })
            $orientacao = if (-not $acessoNegado) {
                "Confira se o terminal esta ligado e se a pasta '$destTrimmed' abre no Explorer deste servidor."
            } elseif ($ehDominio) {
                "DOMINIO: libere gravacao na pasta '$destTrimmed' para o computador do servidor."
            } else {
                "WORKGROUP: gere o Setup TECNICO com o usuario e a senha do Windows do terminal e reinstale neste servidor."
            }
            $destinationFailureReason = "o servico nao gravou ($motivoServico) e a copia pelo usuario logado tambem falhou ($($viaUser.Message)). $orientacao"
            Log-Message "AVISO DE REDE: '$destTrimmed': $destinationFailureReason"
        }
    }

    # Unidade virtual (Google Drive G:) que apareceu como existente para o servico (Test-Path G:\ = True),
    # mas cuja subpasta (My Drive / Meu Drive) so aceita gravacao na sessao do usuario logado.
    if (-not $destSuccess -and -not $isNetwork -and (Test-IsSystemAccount) -and ([System.IO.Path]::GetPathRoot($destTrimmed) -ne $dbDrive) -and ($semPermissaoLocal -or (Test-IsGoogleDrivePath -Path $destTrimmed)) -and ($destinationFailureReason -notmatch "Espaco insuficiente")) {
        Log-Message "Unidade '$destTrimmed': o servico nao gravou diretamente. Tentando copiar pela sessao do usuario logado (Google Drive / unidade do usuario)..."
        $viaUserLocal = Copy-ViaLoggedOnUser -DestDir ($destTrimmed.Trim().TrimEnd('\', '/')) -SourceFile $tempGz -Prefix $basePrefix -Keep $keepBackupsCount -ExpectedSha $zipSha -NivelNormal
        if ($viaUserLocal.Ok) {
            $destSuccess = $true
            $localSuccessList += $viaUserLocal.FinalPath
            $viaUserDir = Split-Path $viaUserLocal.FinalPath -Parent
            if (-not [string]::IsNullOrWhiteSpace($viaUserDir) -and $viaUserDir -ne $destTrimmed) {
                Update-GoogleDriveDestinationInConfig -OldPath $destTrimmed -NewPath $viaUserDir
            }
            Log-Message "Backup GZ gravado e CONFERIDO em: $($viaUserLocal.FinalPath) pelo usuario logado $($viaUserLocal.User) (SHA-256 identico a origem; $($viaUserLocal.Removed) backup(s) antigo(s) removido(s) pela retencao)"
        }
    }

    if (-not $destSuccess) {
        if (-not [string]::IsNullOrWhiteSpace($destinationFailureReason)) {
            $destinationFailureReasons[$destTrimmed] = $destinationFailureReason
        }
        if (-not ($failedDestinations -contains $destTrimmed)) {
            $failedDestinations += $destTrimmed
        }
        if ($isNetwork) {
            Log-Message "AVISO DE REDE: O computador remoto '$destTrimmed' esta inacessivel (equipamento offline, desligado ou sem permissao). O backup local permanece 100% seguro."
        } else {
            Log-Message "ERRO: Falha definitiva de copia para o destino local: $destTrimmed"
        }
    }
}

# Unidade do usuario (Google Drive, OneDrive): mesma copia conferida por SHA-256 e mesma
# retencao, feitas pela sessao do usuario logado (unico lugar onde a letra existe).
foreach ($destTrimmed in $userDriveDests) {
    Log-Message "Gravando backup GZ no destino [UNIDADE DO USUARIO] - $destTrimmed"
    $viaUser = Copy-ViaLoggedOnUser -DestDir ($destTrimmed.TrimEnd('\', '/')) -SourceFile $tempGz -Prefix $basePrefix -Keep $keepBackupsCount -ExpectedSha $zipSha -NivelNormal
    if ($viaUser.Ok) {
        if ($destTrimmed.StartsWith("\\")) { $networkSuccessList += $viaUser.FinalPath } else { $localSuccessList += $viaUser.FinalPath }
        $viaUserDir = Split-Path $viaUser.FinalPath -Parent
        if (-not [string]::IsNullOrWhiteSpace($viaUserDir) -and $viaUserDir -ne $destTrimmed) {
            Update-GoogleDriveDestinationInConfig -OldPath $destTrimmed -NewPath $viaUserDir
        }
        Log-Message "Backup GZ gravado e CONFERIDO em: $($viaUser.FinalPath) pelo usuario logado $($viaUser.User) (SHA-256 identico a origem; $($viaUser.Removed) backup(s) antigo(s) removido(s) pela retencao)"
    } else {
        $motivoUnidade = "a unidade $([System.IO.Path]::GetPathRoot($destTrimmed)) so existe com um usuario logado (Google Drive, OneDrive ou unidade do usuario) e a copia pela sessao dele falhou: $($viaUser.Message)"
        $destinationFailureReasons[$destTrimmed] = $motivoUnidade
        if (-not ($failedDestinations -contains $destTrimmed)) { $failedDestinations += $destTrimmed }
        Log-Message "AVISO DE DESTINO: '$destTrimmed': $motivoUnidade"
    }
}

# GARANTIA DE FAIL-SAFE LOCAL: Se nenhum destino foi gravado, grava uma copia de ultima
# linha no servidor -- COM retencao e SEM encher o disco do banco de dados.
if ($localSuccessList.Count -eq 0 -and $networkSuccessList.Count -eq 0) {
    $localSafeDir = Select-FailSafeDirectory -DbPath $dbPath -GzSizeMB $gzSizeMB
    if ($null -eq $localSafeDir) {
        Log-Message "ESCUDO FAIL-SAFE: nenhum disco local tem folga segura para a copia de ultima linha. Copia nao gravada para proteger o Firebird."
    } else {
        Log-Message "ESCUDO FAIL-SAFE ATIVADO: Todos os destinos configurados falharam ou estao indisponiveis. Gravando copia de seguranca de ultima linha no servidor local em: $localSafeDir"
        try {
            if (-not (Test-Path $localSafeDir)) { New-Item -ItemType Directory -Path $localSafeDir -Force -ErrorAction Stop | Out-Null }
            $safeFinalPath = Join-Path $localSafeDir $fileName
            Copy-Item -Path $tempGz -Destination $safeFinalPath -Force -ErrorAction Stop
            if (Test-Path $safeFinalPath) {
                # A copia de ultima linha tambem passa pela conferencia: e justamente a que
                # sera usada num desastre, entao nao pode ser aceita sem verificacao.
                $safeSha = Get-Sha256OfFile -Path $safeFinalPath
                if ($safeSha -eq $zipSha) {
                    $localSuccessList += $safeFinalPath
                    Log-Message "Copia de seguranca local gravada e CONFERIDA em: $safeFinalPath"
                    Invoke-RetentionPolicy -Directory $localSafeDir -Prefix $basePrefix -Keep $keepBackupsCount
                } else {
                    Log-Message "ERRO: a copia fail-safe em '$safeFinalPath' nao confere com a origem (SHA-256 divergente). Arquivo descartado."
                    Remove-Item $safeFinalPath -Force -ErrorAction SilentlyContinue
                }
            }
        } catch {
            Log-Message "Aviso no escudo fail-safe local: $_"
        }
    }
}

# --- FASE 6: LIMPEZA FINAL DE ARQUIVOS TEMPORARIOS ---
# A trava de backup so e liberada no FIM (depois do monitor de destinos, e-mails e
# LiveUpdate): antes ela era liberada aqui e essas etapas corriam em paralelo com a
# rotina seguinte.
if (Test-Path $tempGz) { Remove-Item $tempGz -Force -ErrorAction SilentlyContinue }
if (Test-Path $gbakLog) { Remove-Item $gbakLog -Force -ErrorAction SilentlyContinue }

if ($global:routineTimer.IsRunning) { $global:routineTimer.Stop() }
$durationStr = Format-DurationText $global:routineTimer.Elapsed
$gbakDurationStr = if ($global:gbakTimer.ElapsedMilliseconds -gt 0) { Format-DurationText $global:gbakTimer.Elapsed } else { "N/A" }
$zipDurationStr = if ($global:zipTimer.ElapsedMilliseconds -gt 0) { Format-DurationText $global:zipTimer.Elapsed } else { "N/A" }

$compRatio = ""
if ($dbSizeMB -gt 0 -and $gzSizeMB -gt 0) {
    $pct = [Math]::Round((1.0 - ([double]$gzSizeMB / [double]$dbSizeMB)) * 100, 1)
    if ($pct -gt 0) {
        $compRatio = "$pct% menor"
    }
}

$diskInfo = ""
try {
    $driveLetter = [System.IO.Path]::GetPathRoot($dbPath)
    if (-not [string]::IsNullOrWhiteSpace($driveLetter)) {
        $dInfo = New-Object System.IO.DriveInfo($driveLetter)
        if ($dInfo.IsReady) {
            $freeGB = [Math]::Round($dInfo.AvailableFreeSpace / 1GB, 1)
            $totalGB = [Math]::Round($dInfo.TotalSize / 1GB, 1)
            $diskInfo = "$driveLetter ($freeGB GB livres de $totalGB GB)"
        }
    }
} catch {}

# Verificacao de integridade final: ao menos 1 destino deve ter sido gravado com sucesso
if ($localSuccessList.Count -eq 0 -and $networkSuccessList.Count -eq 0) {
    $isNetTask = ($TaskName -match "EXTERN" -or @($allDestinations | Where-Object { $_ -match '^\\\\' }).Count -gt 0)
    if ($isNetTask) {
        $subjectInfo = "Destino Externo Offline / Inacessivel ($TaskName)"
        $errMsg = @"
AVISO DE CONECTIVIDADE / REDE EXTERNA:
O backup do banco de dados foi extraido e compactado com 100% DE SUCESSO no servidor, porem nao foi possivel copiar para o computador de destino na rede ($($failedDestinations -join ', ')) nem gravar a copia de ultima linha no servidor.

Causas mais frequentes para verificar:
1. Computador da Recepcao/Terminal desligado, hibernando ou fora da tomada/rede;
2. Pasta descompartilhada, renomeada ou sem permissao no computador remoto;
3. Pasta sem permissao de gravacao para o servidor nas abas Compartilhamento e Seguranca (teste pelo botao 'Testar Acesso como SYSTEM');
4. Cabo de rede desconectado, oscilacao de Wi-Fi ou IP do terminal alterado;
5. Discos locais do servidor sem espaco livre para a copia de seguranca.
"@
    } else {
        $subjectInfo = "Falha ao Gravar nos Discos Locais ($TaskName)"
        $detalhesLocais = @($failedDestinations | ForEach-Object { if ($destinationFailureReasons.ContainsKey($_)) { "${_}: $($destinationFailureReasons[$_])" } else { "$_" } }) -join "; "
        $errMsg = "ERRO CRITICO: Nao foi possivel gravar nos discos locais do servidor ($($failedDestinations -join ', ')). Motivo(s): $detalhesLocais. Verifique se as unidades locais estao cheias ou sem permissao de gravacao."
    }
    if (-not [string]::IsNullOrEmpty($avisoHwPendente)) { $errMsg += "`n`nATENCAO - NESTA ROTINA TAMBEM HOUVE: $avisoHwPendente" }
    Log-Message $errMsg
    Send-BackupNotification -Status "FALHA" -SubjectInfo $subjectInfo -BodyDetails $errMsg -ZipFile $fileName -ZipSize "$gzSizeMB" -FbkSize "$fbkSizeMB" -DbPath $dbPath -DbSize "$dbSizeMB" -DurationStr $durationStr -GbakDurationStr $gbakDurationStr -ZipDurationStr $zipDurationStr -CompressionRatio $compRatio -FreeSpaceInfo $diskInfo
    if ($TaskName -match "EXTERN" -or $isNetTask) {
        foreach ($destToCheck in $failedDestinations) {
            $motivo = if ($destinationFailureReasons.ContainsKey($destToCheck)) { $destinationFailureReasons[$destToCheck] } else { $networkConfigFailureReason }
            Test-ExternalDestinationsHealth -TaskName $TaskName -Destinations @($destToCheck) -FailureReason $motivo -AllowDisconnect
        }
    }
    # CAMADA AUTO-UPDATE RESILIENTE: Mesmo com falha nos destinos, verifica atualizacao na nuvem
    # para que o cliente receba correcoes e melhorias sem ficar travado em versoes antigas.
    try {
        Invoke-MecLiveUpdate -Force:$ForceUpdate
    } catch {
        Log-Message "Aviso na verificacao de auto-update: $_"
    }
    Exit-BackupLock
    exit 1
}

# Numero de sequencia consumido apenas quando ha backup gravado
Save-BackupSequenceNumber -Prefix $basePrefix -UsedNumber $seqNumber -SequenceFilePath $seqFile

$allSuccessList = $localSuccessList + $networkSuccessList
if ($failedDestinations.Count -gt 0) {
    Log-Message "Rotina de backup concluida PARCIALMENTE ($($allSuccessList.Count) destino(s) gravado(s), $($failedDestinations.Count) falho(s)/pendente(s): $($failedDestinations -join ', '))."
} else {
    Log-Message "Rotina de backup concluida com SUCESSO! ($($allSuccessList.Count) destino(s) gravado(s))."
}

# Carimba a conclusao para a guarda anti-duplicidade da proxima invocacao e para o
# servico/startup guard decidirem se falta backup apos um reboot.
# Gravado apenas em caso de sucesso: se a rotina falhar, um novo disparo deve poder tentar.
try {
    Invoke-WithMecLock -Name "State" -Script {
        $runs = @{}
        if (Test-Path $lastRunFile) {
            $prevRuns = Read-JsonStateSafe -Path $lastRunFile
            if ($null -eq $prevRuns) {
                Log-Message "Auto-reparo: registro last_run.json estava corrompido (queda de energia) e foi reconstruido automaticamente."
            }
            if ($null -ne $prevRuns) {
                foreach ($prop in $prevRuns.psobject.Properties) { $runs[$prop.Name] = "$($prop.Value)" }
            }
        }
        $runs[$TaskName] = (Get-Date).ToString("o")
        Save-JsonState -Path $lastRunFile -Data $runs
    }
} catch {
    Log-Message "Aviso ao registrar a conclusao da tarefa: $_"
}

$bodyReport = @"
Relatorio de Execucao da Rotina:
Status: $(if ($failedDestinations.Count -gt 0) { 'PARCIALMENTE CONCLUIDO (DESTINOS PENDENTES)' } else { 'SUCESSO COMPLETO' })
Tarefa: $TaskName
Computador / Servidor: $env:COMPUTERNAME
Arquivo Gerado: $fileName
Tamanho Compactado: $gzSizeMB MB
Banco Original: $dbPath ($dbSizeMB MB)

Destinos Gravados com Sucesso:
$($allSuccessList -join "`r`n")
"@

# Rastreamento e Monitoramento Continuo de Destinos (Watchdog 24h)
$netTracker = @{}
$trackerKeys = @()
foreach ($successPath in ($networkSuccessList + $localSuccessList)) {
    $destDir = Split-Path $successPath -Parent
    $netTracker[$destDir] = @{ LastSuccess = (Get-Date).ToString("o"); FirstFailure = $null; LastAlert = $null; LastFailureReason = $null }
    $trackerKeys += $destDir
}
if ($trackerKeys.Count -gt 0) {
    # Preserva o historico existente dos demais destinos; so estes sao renovados
    Save-NetworkTrackerEntries -Entries $netTracker -Keys $trackerKeys
}

# Verificacao Blindada de Saude de Destinos Externos / Rede (24 Horas)
if ($failedDestinations.Count -gt 0) {
    foreach ($destToCheck in $failedDestinations) {
        $failureReasonForDestination = $networkConfigFailureReason
        if ($destinationFailureReasons.ContainsKey($destToCheck)) {
            $failureReasonForDestination = $destinationFailureReasons[$destToCheck]
        }
        Test-ExternalDestinationsHealth -TaskName $TaskName -Destinations @($destToCheck) -FailureReason $failureReasonForDestination -AllowDisconnect
    }
}

if ($failedDestinations.Count -gt 0) {
    $bodyReport += @"

Avisos de Destinos Nao Sincronizados / Com Falha:
$($failedDestinations -join "`r`n")
(Observacao: O backup local no servidor foi concluido com 100% de integridade. Verifique se os computadores da rede acima estao ligados ou se as unidades existem.)
"@
    Send-BackupNotification -Status "SUCESSO" -SubjectInfo "Backup $TaskName Concluido Parcialmente ($gzSizeMB MB) [Alerta Destino]" -BodyDetails $bodyReport -ZipFile $fileName -ZipSize "$gzSizeMB" -FbkSize "$fbkSizeMB" -DbPath $dbPath -DbSize "$dbSizeMB" -DurationStr $durationStr -GbakDurationStr $gbakDurationStr -ZipDurationStr $zipDurationStr -CompressionRatio $compRatio -FreeSpaceInfo $diskInfo -SuccessDests $allSuccessList -WarningDests $failedDestinations
} else {
    Send-BackupNotification -Status "SUCESSO" -SubjectInfo "Backup $TaskName Concluido com Sucesso ($gzSizeMB MB)" -BodyDetails $bodyReport -ZipFile $fileName -ZipSize "$gzSizeMB" -FbkSize "$fbkSizeMB" -DbPath $dbPath -DbSize "$dbSizeMB" -DurationStr $durationStr -GbakDurationStr $gbakDurationStr -ZipDurationStr $zipDurationStr -CompressionRatio $compRatio -FreeSpaceInfo $diskInfo -SuccessDests $allSuccessList -WarningDests @()
}

# Backup salvo so na 2a rodada: agora que ja esta gravado nos destinos, o aviso de
# hardware segue a escada (1o agora, 2o +3 dias, 3o +7 dias, depois silencio).
if (-not [string]::IsNullOrEmpty($avisoHwPendente)) {
    Send-BackupNotification -Status "AVISO_HARDWARE" -SubjectInfo "Instabilidade de Disco ou Memoria ($TaskName)" -BodyDetails $avisoHwPendente -ZipFile $fileName -ZipSize "$gzSizeMB" -FbkSize "$fbkSizeMB" -DbPath $dbPath -DbSize "$dbSizeMB" -DurationStr $durationStr -GbakDurationStr $gbakDurationStr -ZipDurationStr $zipDurationStr -CompressionRatio $compRatio -FreeSpaceInfo $diskInfo -SuccessDests $allSuccessList -HardwareSmartFail $hwSmartFail
}

# A auditoria diaria NAO roda mais dentro da rotina de backup: ela e disparada so
# pelo servico (03:30, -RunAuditOnly -ScheduledAudit) com trava propria. Rodar nos
# dois lugares gerava duas auditorias no mesmo dia disputando a mesma sandbox.

# CAMADA AUTO-UPDATE EM NUVEM (MEC LiveUpdate assinado)
try {
    Invoke-MecLiveUpdate -Force:$ForceUpdate
} catch {
    Log-Message "Aviso na verificacao de auto-update: $_"
}

Exit-BackupLock
Log-Message "======================================================"
exit 0
