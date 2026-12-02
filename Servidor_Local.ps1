$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $MyInvocation.MyCommand.Path
$engine = Join-Path $root 'engine\stl2step.exe'
$maxBytes = 200MB
$listener = [Net.Sockets.TcpListener]::new([Net.IPAddress]::Loopback, 8765)

function Send-Response($stream, [int]$status, [string]$reason, [string]$type, [byte[]]$body, [hashtable]$headers = @{}) {
  $head = "HTTP/1.1 $status $reason`r`nContent-Type: $type`r`nContent-Length: $($body.Length)`r`nConnection: close`r`nX-Content-Type-Options: nosniff`r`n"
  foreach ($key in $headers.Keys) { $head += "$key`: $($headers[$key])`r`n" }
  $head += "`r`n"
  $headBytes = [Text.Encoding]::ASCII.GetBytes($head)
  $stream.Write($headBytes, 0, $headBytes.Length)
  if ($body.Length) { $stream.Write($body, 0, $body.Length) }
  $stream.Flush()
}

function Send-Text($stream, [int]$status, [string]$reason, [string]$message) {
  Send-Response $stream $status $reason 'text/plain; charset=utf-8' ([Text.Encoding]::UTF8.GetBytes($message))
}

function Read-HttpRequest($stream) {
  $headerBuffer = [IO.MemoryStream]::new()
  $matched = 0
  while ($headerBuffer.Length -lt 65536) {
    $value = $stream.ReadByte()
    if ($value -lt 0) { throw 'Conexão HTTP interrompida.' }
    $headerBuffer.WriteByte([byte]$value)
    if (($matched -eq 0 -and $value -eq 13) -or ($matched -eq 2 -and $value -eq 13)) { $matched++ }
    elseif (($matched -eq 1 -and $value -eq 10) -or ($matched -eq 3 -and $value -eq 10)) { $matched++ }
    else { $matched = if ($value -eq 13) { 1 } else { 0 } }
    if ($matched -eq 4) { break }
  }
  if ($matched -ne 4) { throw 'Cabeçalho HTTP inválido ou muito grande.' }
  $text = [Text.Encoding]::ASCII.GetString($headerBuffer.ToArray())
  $lines = $text -split "`r`n"
  $start = $lines[0] -split ' ', 3
  if ($start.Count -lt 2) { throw 'Requisição HTTP inválida.' }
  $headers = @{}
  foreach ($line in $lines | Select-Object -Skip 1) {
    $colon = $line.IndexOf(':')
    if ($colon -gt 0) { $headers[$line.Substring(0, $colon).Trim().ToLowerInvariant()] = $line.Substring($colon + 1).Trim() }
  }
  return [pscustomobject]@{ Method = $start[0]; Target = [Uri]::new([Uri]'http://127.0.0.1:8765/', $start[1]); Headers = $headers }
}

function Read-Body($stream, [long]$length) {
  if ($length -lt 0 -or $length -gt $maxBytes) { throw 'STL_TOO_LARGE' }
  $memory = [IO.MemoryStream]::new()
  $buffer = New-Object byte[] 65536
  $remaining = $length
  while ($remaining -gt 0) {
    $read = $stream.Read($buffer, 0, [int][Math]::Min($buffer.Length, $remaining))
    if ($read -le 0) { throw 'Upload interrompido.' }
    $memory.Write($buffer, 0, $read)
    $remaining -= $read
  }
  return ,$memory.ToArray()
}

$listener.Start()
$lastActivity = [DateTime]::UtcNow
try {
  while ($listener.Server.IsBound) {
    if (-not $listener.Pending()) {
      if (([DateTime]::UtcNow - $lastActivity).TotalMinutes -ge 30) { break }
      Start-Sleep -Milliseconds 200
      continue
    }
    $client = $listener.AcceptTcpClient()
    $lastActivity = [DateTime]::UtcNow
    $client.ReceiveTimeout = 300000
    $stream = $client.GetStream()
    try {
      $request = Read-HttpRequest $stream
      $path = $request.Target.AbsolutePath
      if ($request.Method -eq 'GET' -and $path -eq '/health') {
        Send-Text $stream 200 'OK' 'ok'
      } elseif ($request.Method -eq 'GET' -and $path -eq '/') {
        $page = [IO.File]::ReadAllBytes((Join-Path $root 'index.html'))
        Send-Response $stream 200 'OK' 'text/html; charset=utf-8' $page
      } elseif ($request.Method -eq 'POST' -and $path -eq '/step-preview') {
        $lengthText = $request.Headers['content-length']
        $length = 0L
        if (-not [long]::TryParse($lengthText, [ref]$length) -or $length -lt 100 -or $length -gt $maxBytes) {
          Send-Text $stream 413 'Payload Too Large' 'O STEP precisa ter entre 100 bytes e 200 MB.'
          continue
        }
        if (-not (Test-Path -LiteralPath $engine)) {
          Send-Text $stream 500 'Engine Missing' 'O motor OpenCascade não está instalado na pasta engine.'
          continue
        }
        $body = Read-Body $stream $length
        $folder = Join-Path ([IO.Path]::GetTempPath()) ('forma-preview-' + [Guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($folder) | Out-Null
        try {
          $stepPath = Join-Path $folder 'model.step'
          $meshPath = Join-Path $folder 'model.stl'
          $edgesPath = Join-Path $folder 'model.edges'
          [IO.File]::WriteAllBytes($stepPath, $body)
          $psi = [Diagnostics.ProcessStartInfo]::new()
          $psi.FileName = $engine
          $psi.WorkingDirectory = Split-Path -Parent $engine
          $psi.UseShellExecute = $false
          $psi.CreateNoWindow = $true
          $psi.RedirectStandardOutput = $true
          $psi.RedirectStandardError = $true
          $psi.Arguments = '--mesh "' + $stepPath + '" -o "' + $meshPath + '" --edges "' + $edgesPath + '" --quiet'
          $process = [Diagnostics.Process]::new()
          $process.StartInfo = $psi
          [void]$process.Start()
          $stdoutTask = $process.StandardOutput.ReadToEndAsync()
          $stderrTask = $process.StandardError.ReadToEndAsync()
          $process.WaitForExit()
          $stdout = $stdoutTask.Result
          $stderr = $stderrTask.Result
          $resultLine = ($stdout -split "`r?`n" | Where-Object { $_.StartsWith('MESH_RESULT ') } | Select-Object -Last 1)
          $stats = [pscustomobject]@{}
          if ($resultLine) { try { $stats = $resultLine.Substring(12) | ConvertFrom-Json } catch { } }
          $meshInfo = Get-Item -LiteralPath $meshPath -ErrorAction SilentlyContinue
          $edgeInfo = Get-Item -LiteralPath $edgesPath -ErrorAction SilentlyContinue
          if ($process.ExitCode -ne 0 -or -not $meshInfo -or $meshInfo.Length -lt 84 -or ($resultLine -and -not $stats.ok)) {
            $tail = ($stderr.Trim() -split "`r?`n" | Select-Object -Last 6) -join ' '
            $message = if ($tail) { $tail } else { 'Não foi possível triangular o STEP para a prévia.' }
            if ($message.Length -gt 1500) { $message = $message.Substring($message.Length - 1500) }
            Send-Text $stream 422 'STEP Preview Failed' $message
            continue
          }
          $meshBytes = [IO.File]::ReadAllBytes($meshPath)
          $edgeBytes = if ($edgeInfo) { [IO.File]::ReadAllBytes($edgesPath) } else { [byte[]]@() }
          $memory = [IO.MemoryStream]::new()
          $memory.Write($meshBytes, 0, $meshBytes.Length)
          if ($edgeBytes.Length) { $memory.Write($edgeBytes, 0, $edgeBytes.Length) }
          $previewBody = $memory.ToArray()
          $headers = @{'X-Forma-Mesh-Bytes'=[string]$meshBytes.Length;'X-Forma-Edges-Bytes'=[string]$edgeBytes.Length;'X-Forma-Faces'=[string]$stats.faces;'X-Forma-Triangles'=[string]$stats.triangles}
          Send-Response $stream 200 'OK' 'application/octet-stream' $previewBody $headers
        } finally {
          Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        }
      } elseif ($request.Method -eq 'POST' -and $path -eq '/convert') {
        $lengthText = $request.Headers['content-length']
        $length = 0L
        if (-not [long]::TryParse($lengthText, [ref]$length) -or $length -lt 1 -or $length -gt $maxBytes) {
          Send-Text $stream 413 'Payload Too Large' 'O STL precisa ter entre 1 byte e 200 MB.'
          continue
        }
        if (-not (Test-Path -LiteralPath $engine)) {
          Send-Text $stream 500 'Engine Missing' 'O motor OpenCascade não está instalado na pasta engine.'
          continue
        }
        $query = [System.Web.HttpUtility]::ParseQueryString($request.Target.Query)
        $scaleText = $query['unit']
        if ($scaleText -notin @('1', '10', '1000', '25.4')) {
          Send-Text $stream 400 'Bad Request' 'Unidade do STL inválida.'
          continue
        }
        $body = Read-Body $stream $length
        $folder = Join-Path ([IO.Path]::GetTempPath()) ('forma-' + [Guid]::NewGuid().ToString('N'))
        [IO.Directory]::CreateDirectory($folder) | Out-Null
        try {
          $inputPath = Join-Path $folder 'input.stl'
          $outputPath = Join-Path $folder 'output.step'
          [IO.File]::WriteAllBytes($inputPath, $body)
          $psi = [Diagnostics.ProcessStartInfo]::new()
          $psi.FileName = $engine
          $psi.WorkingDirectory = Split-Path -Parent $engine
          $psi.UseShellExecute = $false
          $psi.CreateNoWindow = $true
          $psi.RedirectStandardOutput = $true
          $psi.RedirectStandardError = $true
          # Let the engine use its automatic worker count. The STEP is re-read
          # immediately by /step-preview, so skip the redundant verification pass.
          $psi.Arguments = '"' + $inputPath + '" "' + $outputPath + '" --engine trueform --schema AP214 --quiet --no-verify'
          if ($scaleText -eq '25.4') { $psi.Arguments += ' --units in' }
          elseif ($scaleText -ne '1') { $psi.Arguments += ' --scale ' + $scaleText }
          $process = [Diagnostics.Process]::new()
          $process.StartInfo = $psi
          [void]$process.Start()
          $stdoutTask = $process.StandardOutput.ReadToEndAsync()
          $stderrTask = $process.StandardError.ReadToEndAsync()
          $process.WaitForExit()
          $stdout = $stdoutTask.Result
          $stderr = $stderrTask.Result
          $resultLine = ($stdout -split "`r?`n" | Where-Object { $_.StartsWith('RESULT ') } | Select-Object -Last 1)
          $stats = [pscustomobject]@{}
          if ($resultLine) { try { $stats = $resultLine.Substring(7) | ConvertFrom-Json } catch { } }
          $stepInfo = Get-Item -LiteralPath $outputPath -ErrorAction SilentlyContinue
          if ($process.ExitCode -eq 1 -or -not $stepInfo -or $stepInfo.Length -lt 100 -or ($resultLine -and -not $stats.ok)) {
            $tail = ($stderr.Trim() -split "`r?`n" | Select-Object -Last 6) -join ' '
            $message = if ($tail) { $tail } else { 'O motor não conseguiu criar um STEP válido.' }
            if ($message.Length -gt 1500) { $message = $message.Substring($message.Length - 1500) }
            Send-Text $stream 422 'Conversion Failed' $message
            continue
          }
          $clientStats = [ordered]@{
            solids = $stats.solids
          facesAfterSmooth = $stats.facesAfterSmooth
            smoothBuiltPlanes = $stats.smoothBuiltPlanes
            smoothBuiltCylinders = $stats.smoothBuiltCylinders
            smoothBuiltCones = $stats.smoothBuiltCones
            smoothBuiltTori = $stats.smoothBuiltTori
            smoothBuiltSpheres = $stats.smoothBuiltSpheres
            smoothBuiltFillets = $stats.smoothBuiltFillets
            smoothFacetFaces = $stats.smoothFacetFaces
            warnings = @($stats.warnings | Select-Object -First 8)
            warningCount = @($stats.warnings).Count
          }
          $statsHeader = [Convert]::ToBase64String([Text.Encoding]::UTF8.GetBytes(($clientStats | ConvertTo-Json -Compress -Depth 4)))
          $name = [Uri]::UnescapeDataString($query['name'])
          $safeName = [IO.Path]::GetFileNameWithoutExtension([IO.Path]::GetFileName($name)) -replace '[^\p{L}\p{N} _.-]', ''
          if (-not $safeName) { $safeName = 'modelo' }
          $encodedName = [Uri]::EscapeDataString($safeName + '.step')
          $step = [IO.File]::ReadAllBytes($outputPath)
          Send-Response $stream 200 'OK' 'application/step' $step @{'X-Forma-Stats'=$statsHeader;'X-Forma-FileName'=$encodedName}
        } finally {
          Remove-Item -LiteralPath $folder -Recurse -Force -ErrorAction SilentlyContinue
        }
      } else {
        Send-Text $stream 404 'Not Found' 'Rota local não encontrada.'
      }
    } catch {
      $message = $_.Exception.Message
      if ($message -eq 'STL_TOO_LARGE') { Send-Text $stream 413 'Payload Too Large' 'O STL excede 200 MB.' }
      else { try { Send-Text $stream 500 'Internal Server Error' ('Falha no conversor local: ' + $message) } catch { } }
    } finally {
      $stream.Dispose()
      $client.Close()
    }
  }
} finally {
  $listener.Stop()
}

