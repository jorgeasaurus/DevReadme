# PowerShell version of today.py
# Fine-grained personal access token with All Repositories access:
# Account permissions: read:Followers, read:Starring, read:Watching
# Repository permissions: read:Commit statuses, read:Contents, read:Issues, read:Metadata, read:Pull Requests

$ErrorActionPreference = "Stop"

# Check for environment variables (GitHub Actions) first, fall back to env.ps1 (local dev)
if (-not $env:ACCESS_TOKEN -or -not $env:USER_NAME) {
    if (Test-Path ".\env.ps1") {
        . .\env.ps1
    }
    else {
        throw "Environment variables ACCESS_TOKEN and USER_NAME not set, and env.ps1 file not found!"
    }
}

if (Test-Path ".\config.ps1") {
    . .\config.ps1
}
else {
    throw "config.ps1 file not found! Please create it from the template."
}

$HEADERS = @{
    Authorization = "token $env:ACCESS_TOKEN"
    "Content-Type" = "application/json"
}
$USER_NAME = $env:USER_NAME
$QUERY_COUNT = @{
    user_getter = 0
    follower_getter = 0
    graph_repos_stars = 0
    recursive_loc = 0
    graph_commits = 0
    loc_query = 0
}
$OWNER_ID = $null

function Get-SHA256Hash {
    param(
        [string]$InputString
    )

    $hasher = [System.Security.Cryptography.SHA256]::Create()
    try {
        $hashBytes = $hasher.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($InputString))
        return -join ($hashBytes | ForEach-Object { $_.ToString("x2") })
    }
    finally {
        $hasher.Dispose()
    }
}

function Remove-EscapedBang {
    # PowerShell 7 on macOS/Linux adds backslash before ! in strings
    # This breaks GraphQL queries - remove the spurious backslash
    param([string]$Text)
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($Text)
    $result = [System.Collections.Generic.List[byte]]::new()
    for ($i = 0; $i -lt $bytes.Length; $i++) {
        if ($bytes[$i] -eq 0x5C -and ($i + 1) -lt $bytes.Length -and $bytes[$i + 1] -eq 0x21) {
            continue  # Skip backslash before !
        }
        $result.Add($bytes[$i])
    }
    return [System.Text.Encoding]::UTF8.GetString($result.ToArray())
}

function Get-DailyReadme {
    param(
        [int]$BirthYear
    )

    $years = (Get-Date).Year - $BirthYear
    $yearPlural = if ($years -ne 1) { "s" } else { "" }

    return "$years year$yearPlural"
}

function Invoke-GraphQLWithRetry {
    param(
        [string]$FuncName,
        [string]$Body,
        [int]$MaxRetries = 3,
        [int]$BaseDelaySeconds = 2
    )

    for ($attempt = 0; $attempt -le $MaxRetries; $attempt++) {
        try {
            return Invoke-RestMethod -Uri "https://api.github.com/graphql" -Method Post -Headers $HEADERS -Body $Body -TimeoutSec 30
        }
        catch {
            $statusCode = $null
            if ($null -ne $_.Exception.Response) {
                try {
                    $statusCode = [int]$_.Exception.Response.StatusCode
                }
                catch {
                    $statusCode = $_.Exception.Response.StatusCode.value__
                }
            }

            $isTransient = $statusCode -in @(429, 502, 503, 504)
            if ($isTransient -and $attempt -lt $MaxRetries) {
                $delay = [int]($BaseDelaySeconds * [Math]::Pow(2, $attempt))
                if ($null -ne $_.Exception.Response -and $null -ne $_.Exception.Response.Headers) {
                    $retryAfterValues = $null
                    if ($_.Exception.Response.Headers.TryGetValues("Retry-After", [ref]$retryAfterValues)) {
                        $parsedSeconds = 0
                        if ([int]::TryParse(($retryAfterValues | Select-Object -First 1), [ref]$parsedSeconds) -and $parsedSeconds -gt 0) {
                            $delay = [Math]::Min($parsedSeconds, 60)
                        }
                    }
                }
                Write-Warning "$FuncName received transient HTTP $statusCode (attempt $($attempt + 1)/$($MaxRetries + 1)). Retrying in $delay seconds..."
                Start-Sleep -Seconds $delay
                continue
            }

            throw
        }
    }
}

function Invoke-SimpleRequest {
    param(
        [string]$FuncName,
        [string]$Query,
        [hashtable]$Variables
    )

    # PowerShell 7 on macOS/Linux escapes ! in here-strings - fix it
    $Query = Remove-EscapedBang -Text $Query

    $body = @{
        query = $Query
        variables = $Variables
    } | ConvertTo-Json -Depth 10

    try {
        $response = Invoke-GraphQLWithRetry -FuncName $FuncName -Body $body
        return $response
    }
    catch {
        $statusCode = if ($null -ne $_.Exception.Response) {
            try { [int]$_.Exception.Response.StatusCode } catch { $_.Exception.Response.StatusCode.value__ }
        } else { "unknown" }
        Write-Error "$FuncName has failed with status code $statusCode : $($_.Exception.Message)"
        throw
    }
}

function Get-GraphCommits {
    param(
        [string]$StartDate,
        [string]$EndDate
    )
    
    $script:QUERY_COUNT.graph_commits++
    
    $query = @"
query(`$start_date: DateTime!, `$end_date: DateTime!, `$login: String!) {
    user(login: `$login) {
        contributionsCollection(from: `$start_date, to: `$end_date) {
            contributionCalendar {
                totalContributions
            }
        }
    }
}
"@
    
    $variables = @{
        start_date = $StartDate
        end_date = $EndDate
        login = $USER_NAME
    }
    
    $result = Invoke-SimpleRequest -FuncName "Get-GraphCommits" -Query $query -Variables $variables
    return [int]$result.data.user.contributionsCollection.contributionCalendar.totalContributions
}

function Get-GraphReposStars {
    param(
        [string]$CountType,
        [string[]]$OwnerAffiliation,
        $Cursor = $null  # Not typed as [string] so $null stays null
    )

    $query = @"
query (`$owner_affiliation: [RepositoryAffiliation], `$login: String!, `$cursor: String) {
    user(login: `$login) {
        repositories(first: 100, after: `$cursor, ownerAffiliations: `$owner_affiliation) {
            totalCount
            edges {
                node {
                    ... on Repository {
                        nameWithOwner
                        stargazers {
                            totalCount
                        }
                    }
                }
            }
            pageInfo {
                endCursor
                hasNextPage
            }
        }
    }
}
"@

    $totalStars = 0
    $currentCursor = $Cursor

    do {
        $script:QUERY_COUNT.graph_repos_stars++

        # Only include cursor if it has a value
        $variables = @{
            owner_affiliation = $OwnerAffiliation
            login = $USER_NAME
        }
        if ($null -ne $currentCursor -and $currentCursor -ne "") {
            $variables['cursor'] = $currentCursor
        }

        $result = Invoke-SimpleRequest -FuncName "Get-GraphReposStars" -Query $query -Variables $variables
        $repositories = $result.data.user.repositories

        if ($CountType -eq "repos") {
            return $repositories.totalCount
        }
        elseif ($CountType -eq "stars") {
            $totalStars += Get-StarsCounter -Data $repositories.edges
            if ($repositories.pageInfo.hasNextPage -and $repositories.pageInfo.endCursor) {
                $currentCursor = $repositories.pageInfo.endCursor
            }
            else {
                return $totalStars
            }
        }
        else {
            throw "Unsupported CountType '$CountType'. Expected 'repos' or 'stars'."
        }
    } while ($true)
}

function Get-RecursiveLoc {
    param(
        [string]$Owner,
        [string]$RepoName,
        [array]$Data,
        [array]$CacheComment,
        [int]$AdditionTotal = 0,
        [int]$DeletionTotal = 0,
        [int]$MyCommits = 0,
        $Cursor = $null  # Not typed as [string] so $null stays null
    )

    $script:QUERY_COUNT.recursive_loc++
    
    $query = @"
query (`$repo_name: String!, `$owner: String!, `$cursor: String) {
    repository(name: `$repo_name, owner: `$owner) {
        defaultBranchRef {
            target {
                ... on Commit {
                    history(first: 100, after: `$cursor) {
                        totalCount
                        edges {
                            node {
                                ... on Commit {
                                    committedDate
                                }
                                author {
                                    user {
                                        id
                                    }
                                }
                                deletions
                                additions
                            }
                        }
                        pageInfo {
                            endCursor
                            hasNextPage
                        }
                    }
                }
            }
        }
    }
}
"@
    
    # Only include cursor if it has a value (GraphQL treats null differently than omitted)
    $variables = @{
        repo_name = $RepoName
        owner = $Owner
    }
    if ($null -ne $Cursor -and $Cursor -ne "") {
        $variables['cursor'] = $Cursor
    }

    # PowerShell 7 on macOS/Linux escapes ! in here-strings - fix it
    $query = Remove-EscapedBang -Text $query

    $body = @{
        query = $query
        variables = $variables
    } | ConvertTo-Json -Depth 10

    try {
        $response = Invoke-GraphQLWithRetry -FuncName "Get-RecursiveLoc ($Owner/$RepoName)" -Body $body

        if ($null -ne $response.data.repository.defaultBranchRef) {
            return Get-LocCounterOneRepo -Owner $Owner -RepoName $RepoName -Data $Data -CacheComment $CacheComment `
                -History $response.data.repository.defaultBranchRef.target.history `
                -AdditionTotal $AdditionTotal -DeletionTotal $DeletionTotal -MyCommits $MyCommits
        }
        else {
            return @(0, 0, 0)
        }
    }
    catch {
        Save-ForceCloseFile -Data $Data -CacheComment $CacheComment
        $statusCode = if ($null -ne $_.Exception.Response) {
            try { [int]$_.Exception.Response.StatusCode } catch { $_.Exception.Response.StatusCode.value__ }
        } else { $null }
        if ($statusCode -eq 403) {
            throw "Too many requests in a short amount of time! You've hit the non-documented anti-abuse limit!"
        }
        throw "Get-RecursiveLoc has failed with: $($_.Exception.Message)"
    }
}

function Get-LocCounterOneRepo {
    param(
        [string]$Owner,
        [string]$RepoName,
        [array]$Data,
        [array]$CacheComment,
        $History,
        [int]$AdditionTotal,
        [int]$DeletionTotal,
        [int]$MyCommits
    )
    
    foreach ($node in $History.edges) {
        if ($null -ne $node.node.author.user -and $node.node.author.user.id -eq $script:OWNER_ID.id) {
            $MyCommits++
            $AdditionTotal += $node.node.additions
            $DeletionTotal += $node.node.deletions
        }
    }
    
    if ($History.edges.Count -eq 0 -or -not $History.pageInfo.hasNextPage) {
        return @($AdditionTotal, $DeletionTotal, $MyCommits)
    }
    else {
        return Get-RecursiveLoc -Owner $Owner -RepoName $RepoName -Data $Data -CacheComment $CacheComment `
            -AdditionTotal $AdditionTotal -DeletionTotal $DeletionTotal -MyCommits $MyCommits `
            -Cursor $History.pageInfo.endCursor
    }
}

function Get-LocQuery {
    param(
        [string[]]$OwnerAffiliation,
        [int]$CommentSize = 0,
        [bool]$ForceCache = $false,
        $Cursor = $null,  # Not typed as [string] so $null stays null
        [array]$Edges = @()
    )
    
    $script:QUERY_COUNT.loc_query++
    
    $query = @"
query (`$owner_affiliation: [RepositoryAffiliation], `$login: String!, `$cursor: String) {
    user(login: `$login) {
        repositories(first: 60, after: `$cursor, ownerAffiliations: `$owner_affiliation) {
            edges {
                node {
                    ... on Repository {
                        nameWithOwner
                        defaultBranchRef {
                            target {
                                ... on Commit {
                                    history {
                                        totalCount
                                    }
                                }
                            }
                        }
                    }
                }
            }
            pageInfo {
                endCursor
                hasNextPage
            }
        }
    }
}
"@
    
    # Only include cursor if it has a value
    $variables = @{
        owner_affiliation = $OwnerAffiliation
        login = $USER_NAME
    }
    if ($null -ne $Cursor -and $Cursor -ne "") {
        $variables['cursor'] = $Cursor
    }

    $result = Invoke-SimpleRequest -FuncName "Get-LocQuery" -Query $query -Variables $variables
    
    if ($result.data.user.repositories.pageInfo.hasNextPage) {
        $Edges += $result.data.user.repositories.edges
        return Get-LocQuery -OwnerAffiliation $OwnerAffiliation -CommentSize $CommentSize -ForceCache $ForceCache `
            -Cursor $result.data.user.repositories.pageInfo.endCursor -Edges $Edges
    }
    else {
        return New-CacheBuilder -Edges ($Edges + $result.data.user.repositories.edges) -CommentSize $CommentSize -ForceCache $ForceCache
    }
}

function New-CacheBuilder {
    param(
        [array]$Edges,
        [int]$CommentSize,
        [bool]$ForceCache
    )
    
    $cached = $true
    $hashString = Get-SHA256Hash -InputString $USER_NAME
    $filename = "cache/$hashString.txt"
    
    if (Test-Path $filename) {
        $data = Get-Content $filename
    }
    else {
        $data = @()
        if ($CommentSize -gt 0) {
            for ($i = 0; $i -lt $CommentSize; $i++) {
                $data += "This line is a comment block. Write whatever you want here."
            }
        }
        Set-Content -Path $filename -Value $data
    }
    
    if (($data.Count - $CommentSize) -ne $Edges.Count -or $ForceCache) {
        $cached = $false
        Clear-FlushCache -Edges $Edges -Filename $filename -CommentSize $CommentSize
        $data = Get-Content $filename
    }
    
    $cacheComment = @(if ($CommentSize -gt 0 -and $CommentSize -le $data.Count) { $data[0..($CommentSize - 1)] })
    $data = @(if ($CommentSize -gt 0 -and $CommentSize -lt $data.Count) { $data[$CommentSize..($data.Count - 1)] } elseif ($CommentSize -ge $data.Count) { @() } else { $data })
    
    $totalRepos = $Edges.Count
    for ($index = 0; $index -lt $Edges.Count; $index++) {
        $repoName = $Edges[$index].node.nameWithOwner
        $percentComplete = [math]::Round((($index + 1) / $totalRepos) * 100)
        Write-Progress -Activity "Processing repositories for LOC" -Status "[$($index + 1)/$totalRepos] $repoName" -PercentComplete $percentComplete

        # Ensure cache data has enough entries
        if ($index -ge $data.Count) {
            Write-Warning "Cache file has fewer entries than expected. Rebuilding cache."
            Clear-FlushCache -Edges $Edges -Filename $filename -CommentSize $CommentSize
            $data = Get-Content $filename
            if ($CommentSize -gt 0 -and $CommentSize -lt $data.Count) { $data = $data[$CommentSize..($data.Count - 1)] }
            elseif ($CommentSize -ge $data.Count) { $data = @() }
        }

        $parts = $data[$index] -split '\s+'
        if ($parts.Count -lt 5) {
            Write-Warning "Invalid cache line at index $index. Skipping."
            continue
        }

        $repoHash = $parts[0]
        $commitCount = [int]$parts[1]

        $nodeHashString = Get-SHA256Hash -InputString $Edges[$index].node.nameWithOwner

        if ($repoHash -eq $nodeHashString) {
            try {
                if ($null -ne $Edges[$index].node.defaultBranchRef -and
                    $commitCount -ne $Edges[$index].node.defaultBranchRef.target.history.totalCount) {
                    $ownerRepo = $Edges[$index].node.nameWithOwner -split '/'
                    $loc = Get-RecursiveLoc -Owner $ownerRepo[0] -RepoName $ownerRepo[1] -Data $data -CacheComment $cacheComment
                    $data[$index] = "$repoHash $($Edges[$index].node.defaultBranchRef.target.history.totalCount) $($loc[2]) $($loc[0]) $($loc[1])"
                }
            }
            catch {
                Write-Warning "Error processing $($Edges[$index].node.nameWithOwner): $_ — preserving existing cached entry."
            }
        }
    }
    Write-Progress -Activity "Processing repositories for LOC" -Completed
    
    $allLines = $cacheComment + $data
    Set-Content -Path $filename -Value $allLines
    
    $locAdd = 0
    $locDel = 0
    foreach ($line in $data) {
        $loc = $line -split '\s+'
        $locAdd += [int]$loc[3]
        $locDel += [int]$loc[4]
    }
    
    return @($locAdd, $locDel, ($locAdd - $locDel), $cached)
}

function Clear-FlushCache {
    param(
        [array]$Edges,
        [string]$Filename,
        [int]$CommentSize
    )
    
    $data = @()
    if (Test-Path $Filename) {
        $allData = Get-Content $Filename
        if ($CommentSize -gt 0 -and $allData.Count -ge $CommentSize) {
            $data = $allData[0..($CommentSize - 1)]
        }
    }
    
    foreach ($node in $Edges) {
        $hashString = Get-SHA256Hash -InputString $node.node.nameWithOwner
        $data += "$hashString 0 0 0 0"
    }
    
    Set-Content -Path $Filename -Value $data
}

function Add-Archive {
    $data = Get-Content "cache/repository_archive.txt"
    $oldData = $data
    
    # Validate array bounds before slicing
    if ($data.Count -lt 11) {
        Write-Warning "repository_archive.txt has insufficient data"
        return @(0, 0, 0, 0, 0)
    }
    
    $data = $data[7..($data.Count - 4)]
    
    $addedLoc = 0
    $deletedLoc = 0
    $addedCommits = 0
    $contributedRepos = $data.Count
    
    foreach ($line in $data) {
        $parts = $line -split '\s+'
        if ($parts.Count -lt 5) {
            Write-Warning "Invalid archive line format. Skipping."
            continue
        }
        $repoHash = $parts[0]
        $totalCommits = $parts[1]
        $myCommits = $parts[2]
        $addedLoc += [int]$parts[3]
        $deletedLoc += [int]$parts[4]
        if ($myCommits -match '^\d+$') {
            $addedCommits += [int]$myCommits
        }
    }
    
    $lastLineParts = $oldData[-1] -split '\s+'
    if ($lastLineParts.Count -lt 5) {
        Write-Warning "Invalid last line format in archive. Using 0 for additional commits."
        $lastValue = 0
    } else {
        $lastValue = $lastLineParts[4] -replace ',$', ''
    }
    $addedCommits += [int]$lastValue
    
    return @($addedLoc, $deletedLoc, ($addedLoc - $deletedLoc), $addedCommits, $contributedRepos)
}

function Save-ForceCloseFile {
    param(
        [array]$Data,
        [array]$CacheComment
    )
    
    $hashString = Get-SHA256Hash -InputString $USER_NAME
    $filename = "cache/$hashString.txt"
    
    $allLines = $CacheComment + $Data
    Set-Content -Path $filename -Value $allLines
    Write-Host "There was an error while writing to the cache file. The file, $filename, has had the partial data saved and closed."
}

function Get-StarsCounter {
    param(
        [array]$Data
    )
    
    $totalStars = 0
    foreach ($node in $Data) {
        $totalStars += $node.node.stargazers.totalCount
    }
    return $totalStars
}

function Update-SvgOverwrite {
    param(
        [string]$Filename,
        [string]$AgeData,
        [int]$CommitData,
        [int]$StarData,
        [int]$RepoData,
        [int]$ContribData,
        [int]$FollowerData,
        [array]$LocData
    )

    [xml]$svg = Get-Content $Filename

    # TargetWidth from config is 56
    # Length = TargetWidth - keyLength - 1 (colon) - 2 (spaces around dots)
    # Uptime: 56 - 6 - 1 - 2 = 47
    Update-JustifyFormat -Root $svg -ElementId "age_data" -NewText $AgeData -Length 47
    # Repos: 56 - 5 - 1 - 2 = 48
    Update-JustifyFormat -Root $svg -ElementId "repo_data" -NewText $RepoData -Length 48
    # Contributed: 56 - 11 - 1 - 2 = 42
    Update-JustifyFormat -Root $svg -ElementId "contrib_data" -NewText $ContribData -Length 42
    # Stars: 56 - 5 - 1 - 2 = 48
    Update-JustifyFormat -Root $svg -ElementId "star_data" -NewText $StarData -Length 48
    # Commits: 56 - 7 - 1 - 2 = 46
    Update-JustifyFormat -Root $svg -ElementId "commit_data" -NewText $CommitData -Length 46
    # Followers: 56 - 9 - 1 - 2 = 44
    Update-JustifyFormat -Root $svg -ElementId "follower_data" -NewText $FollowerData -Length 44
    # Lines of Code: 56 - 13 - 1 - 2 = 40
    Update-JustifyFormat -Root $svg -ElementId "loc_data" -NewText $LocData[2] -Length 40
    # (+/-): For additions, no dots needed (it's part of the combined value)
    Update-JustifyFormat -Root $svg -ElementId "loc_add" -NewText $LocData[0]
    # (+/-): For the combined line, calculate based on both values
    # Need to update the dots for the combined "(+/-):" line
    # Combined value format: "123++, 456--"
    $addDelValue = ("{0:N0}" -f $LocData[0]) + "++, " + ("{0:N0}" -f $LocData[1]) + "--"
    # (+/-): 56 - 5 - 1 - 2 = 48, minus the combined value length
    $addDelLength = [Math]::Max(0, 48 - $addDelValue.Length)
    if ($addDelLength -le 2) {
        $addDelDots = @('', ' ', '. ')[$addDelLength]
    }
    else {
        $addDelDots = ' ' + ('.' * $addDelLength) + ' '
    }
    Set-FindAndReplace -Root $svg -ElementId "loc_add_del_dots" -NewText $addDelDots
    Update-JustifyFormat -Root $svg -ElementId "loc_del" -NewText $LocData[1]

    $svg.Save((Resolve-Path $Filename).Path)
}

function Update-JustifyFormat {
    param(
        [xml]$Root,
        [string]$ElementId,
        $NewText,
        [int]$Length = 0
    )
    
    if ($NewText -is [int]) {
        $NewText = "{0:N0}" -f $NewText
    }
    $NewText = [string]$NewText
    
    Set-FindAndReplace -Root $Root -ElementId $ElementId -NewText $NewText
    
    $justLen = [Math]::Max(0, $Length - $NewText.Length)
    if ($justLen -le 2) {
        $dotString = @('', ' ', '. ')[$justLen]
    }
    else {
        $dotString = ' ' + ('.' * $justLen) + ' '
    }
    Set-FindAndReplace -Root $Root -ElementId "${ElementId}_dots" -NewText $dotString
}

function Set-FindAndReplace {
    param(
        [xml]$Root,
        [string]$ElementId,
        [string]$NewText
    )
    
    $namespaceManager = New-Object System.Xml.XmlNamespaceManager($Root.NameTable)
    $namespaceManager.AddNamespace("svg", "http://www.w3.org/2000/svg")
    
    $element = $Root.SelectSingleNode("//*[@id='$ElementId']", $namespaceManager)
    if ($element -eq $null) {
        $element = $Root.SelectSingleNode("//*[@id='$ElementId']")
    }
    
    if ($element -ne $null) {
        $element.InnerText = $NewText
    }
}

function Get-CommitCounter {
    param(
        [int]$CommentSize
    )
    
    $totalCommits = 0
    $hashString = Get-SHA256Hash -InputString $USER_NAME
    $filename = "cache/$hashString.txt"
    
    $data = Get-Content $filename
    $data = if ($CommentSize -gt 0 -and $CommentSize -lt $data.Count) { $data[$CommentSize..($data.Count - 1)] } elseif ($CommentSize -ge $data.Count) { @() } else { $data }
    
    foreach ($line in $data) {
        $parts = $line -split '\s+'
        if ($parts.Count -lt 3) {
            Write-Warning "Invalid cache line format. Skipping."
            continue
        }
        $totalCommits += [int]$parts[2]
    }
    
    return $totalCommits
}

function Get-UserGetter {
    param(
        [string]$Username
    )
    
    $script:QUERY_COUNT.user_getter++
    
    $query = @"
query(`$login: String!) {
    user(login: `$login) {
        id
        createdAt
    }
}
"@
    
    $variables = @{ login = $Username }
    $result = Invoke-SimpleRequest -FuncName "Get-UserGetter" -Query $query -Variables $variables
    
    return @{ id = $result.data.user.id }, $result.data.user.createdAt
}

function Get-FollowerGetter {
    param(
        [string]$Username
    )
    
    $script:QUERY_COUNT.follower_getter++
    
    $query = @"
query(`$login: String!) {
    user(login: `$login) {
        followers {
            totalCount
        }
    }
}
"@
    
    $variables = @{ login = $Username }
    $result = Invoke-SimpleRequest -FuncName "Get-FollowerGetter" -Query $query -Variables $variables
    
    return [int]$result.data.user.followers.totalCount
}

function Measure-PerfCounter {
    param(
        [scriptblock]$ScriptBlock,
        [array]$Arguments = @()
    )
    
    $start = Get-Date
    $result = & $ScriptBlock @Arguments
    $end = Get-Date
    $difference = ($end - $start).TotalSeconds
    
    return @($result, $difference)
}

function Write-Formatter {
    param(
        [string]$QueryType,
        [double]$Difference,
        $FunctReturn = $false,
        [int]$Whitespace = 0
    )
    
    $queryFormatted = "   $QueryType`:".PadRight(23)
    Write-Host -NoNewline $queryFormatted
    
    if ($Difference -gt 1) {
        Write-Host ("{0,12}" -f ("{0:N4} s" -f $Difference))
    }
    else {
        Write-Host ("{0,12}" -f ("{0:N4} ms" -f ($Difference * 1000)))
    }
    
    if ($Whitespace) {
        return ("{0:N0}" -f $FunctReturn).PadLeft($Whitespace)
    }
    if ($PSBoundParameters.ContainsKey('FunctReturn')) {
        return $FunctReturn
    }
}

# Main script execution
Write-Host "Calculation times:"

# Get user data
$userData = Measure-PerfCounter -ScriptBlock { Get-UserGetter -Username $USER_NAME }
$script:OWNER_ID = $userData[0][0]
$accDate = $userData[0][1]
$null = Write-Formatter -QueryType "account data" -Difference $userData[1]

# Calculate age
$ageData = Measure-PerfCounter -ScriptBlock { Get-DailyReadme -BirthYear $Config.BirthYear }
$null = Write-Formatter -QueryType "age calculation" -Difference $ageData[1]

# Get LOC data
$totalLoc = Measure-PerfCounter -ScriptBlock { Get-LocQuery -OwnerAffiliation @('OWNER', 'COLLABORATOR', 'ORGANIZATION_MEMBER') -CommentSize $Config.CacheCommentSize }
if ($totalLoc[0][3]) {
    $null = Write-Formatter -QueryType "LOC (cached)" -Difference $totalLoc[1]
}
else {
    $null = Write-Formatter -QueryType "LOC (no cache)" -Difference $totalLoc[1]
}

# Get commit data
$commitData = Measure-PerfCounter -ScriptBlock { Get-CommitCounter -CommentSize $Config.CacheCommentSize }

# Get star data
$starData = Measure-PerfCounter -ScriptBlock { Get-GraphReposStars -CountType "stars" -OwnerAffiliation @('OWNER') }

# Get repo data
$repoData = Measure-PerfCounter -ScriptBlock { Get-GraphReposStars -CountType "repos" -OwnerAffiliation @('OWNER') }

# Get contrib data
$contribData = Measure-PerfCounter -ScriptBlock { Get-GraphReposStars -CountType "repos" -OwnerAffiliation @('OWNER', 'COLLABORATOR', 'ORGANIZATION_MEMBER') }

# Get follower data
$followerData = Measure-PerfCounter -ScriptBlock { Get-FollowerGetter -Username $USER_NAME }

# Add archived data if repository_archive.txt exists and has data
# To use: create cache/repository_archive.txt with your archived repo data
if (Test-Path "cache/repository_archive.txt") {
    $archiveContent = Get-Content "cache/repository_archive.txt"
    if ($archiveContent.Count -ge 11) {
        $archivedData = Add-Archive
        for ($i = 0; $i -lt ($totalLoc[0].Count - 1); $i++) {
            $totalLoc[0][$i] += $archivedData[$i]
        }
        $contribData[0] += $archivedData[-1]
        $commitData[0] += [int]$archivedData[-2]
    }
}

# Format LOC data
for ($i = 0; $i -lt ($totalLoc[0].Count - 1); $i++) {
    $totalLoc[0][$i] = "{0:N0}" -f $totalLoc[0][$i]
}

# Update SVG files
Update-SvgOverwrite -Filename $Config.OutputFiles.Dark -AgeData $ageData[0] -CommitData $commitData[0] `
    -StarData $starData[0] -RepoData $repoData[0] -ContribData $contribData[0] `
    -FollowerData $followerData[0] -LocData $totalLoc[0][0..($totalLoc[0].Count - 2)]

Update-SvgOverwrite -Filename $Config.OutputFiles.Light -AgeData $ageData[0] -CommitData $commitData[0] `
    -StarData $starData[0] -RepoData $repoData[0] -ContribData $contribData[0] `
    -FollowerData $followerData[0] -LocData $totalLoc[0][0..($totalLoc[0].Count - 2)]

# Calculate total time
$totalTime = $userData[1] + $ageData[1] + $totalLoc[1] + $commitData[1] + $starData[1] + $repoData[1] + $contribData[1] + $followerData[1]

# Print summary
Write-Host ""
Write-Host ("Total function time:".PadRight(21) + ("{0,11} s" -f ("{0:N4}" -f $totalTime)))
Write-Host ""
Write-Host "Total GitHub GraphQL API calls:" ("{0,3}" -f ($QUERY_COUNT.Values | Measure-Object -Sum).Sum)
foreach ($key in $QUERY_COUNT.Keys) {
    Write-Host ("   $key`:".PadRight(28) + ("{0,6}" -f $QUERY_COUNT[$key]))
}
