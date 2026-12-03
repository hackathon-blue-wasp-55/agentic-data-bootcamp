BeforeAll {
    . (Join-Path $PSScriptRoot 'FakeCloud.ps1')
    $script:Root = (Resolve-Path (Join-Path $PSScriptRoot '..' '..')).Path
    $script:Automation = Join-Path $script:Root 'labautomation'
    $script:Sub = '00000000-0000-0000-0000-000000000001'
    $script:P1 = '00000000-0000-0000-0000-000000000011'
    $script:P2 = '00000000-0000-0000-0000-000000000012'
    $script:Reader = 'acdd72a7-3385-48ef-bd42-f606fba81ae7'
    $script:Owner = '8e3af657-a8ff-443c-a75c-2fe8c4bcb635'
    $script:OpenAiUser = $global:FakeOpenAiUserRoleId
    $global:FakeContextSubscription = $script:Sub

    function Invoke-ParticipantHook([string]$Participant, [string]$ResourceGroup, [string]$Type = 'resourcegroup') {
        & (Join-Path $script:Automation 'deploy-lab.ps1') -DeploymentType $Type -SubscriptionId $script:Sub `
            -ResourceGroupName $ResourceGroup -PreferredLocation 'swedencentral, northeurope' -AllowedEntraUserIds $Participant
    }
    function Get-Credential($Output) {
        @($Output | Where-Object { $_ -is [hashtable] -and $_.ContainsKey('HackboxCredential') } | ForEach-Object { $_.HackboxCredential })
    }
    function Get-ParamContract([string]$Path) {
        $ast = [System.Management.Automation.Language.Parser]::ParseFile($Path, [ref]$null, [ref]$null)
        foreach ($parameter in $ast.ParamBlock.Parameters) {
            $attribute = $parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'Parameter' }
            $mandatory = @($attribute | ForEach-Object { $_.NamedArguments } | Where-Object ArgumentName -eq 'Mandatory')
            [pscustomobject]@{
                Name        = $parameter.Name.VariablePath.UserPath
                Type        = $parameter.StaticType.Name
                Mandatory   = [bool]($mandatory.Count -gt 0 -and ($mandatory[0].ExpressionOmitted -or $mandatory[0].Argument.Extent.Text -eq '$true'))
                ValidateSet = (@($parameter.Attributes | Where-Object { $_.TypeName.Name -eq 'ValidateSet' } |
                            ForEach-Object { $_.PositionalArguments.Value }) -join ',')
            }
        }
    }
    function Invoke-GlobalHook([string[]]$Participants = @($script:P1, $script:P2)) {
        & (Join-Path $script:Automation 'global-event-deploy.ps1') -SubscriptionId $script:Sub -PreferredLocation @('swedencentral') `
            -AllowedEntraUserIds $Participants
    }
    # Every Azure role the participant holds must sit in their own group: Reader on it, model access below it.
    function Assert-OnlyOwnGroupAccess([string]$Participant, [string]$ResourceGroup) {
        $own = "/subscriptions/$($script:Sub)/resourceGroups/$ResourceGroup"
        $roles = @(Get-FakeParticipantRole $Participant)
        @($roles | Where-Object { $_.Role -eq $script:Reader -and $_.Scope -eq $own }).Count | Should -Be 1
        @($roles | Where-Object { $_.Role -eq $script:OpenAiUser -and $_.Scope -like "$own/providers/Microsoft.CognitiveServices/accounts/*" }).Count | Should -Be 1
        $roles.Count | Should -Be 2
    }
}

Describe 'Lab 00 provisioning hooks' {
BeforeEach {
    New-FakeCloud
    Mock Invoke-WebRequest { Invoke-FakeRequest -Method $Method -Uri $Uri -Body $Body -ContentType $ContentType }
    Mock Start-Sleep {}
    Mock Write-Host {}
    Mock Write-Warning {}
    Mock Initialize-Lab05Data {
        $global:FakeCloud.Lab05Data.Add(@{
                Administrator = $Administrator; Participants = @($Participants); Outputs = $Outputs
                PostgresState = @($global:FakeCloud.Postgres.Values)[0].State
            })
    }
}

Describe 'MicroHack console contract' {
    It 'keeps the documented deploy-lab.ps1 parameter block' {
        $contract = @(Get-ParamContract (Join-Path $script:Automation 'deploy-lab.ps1'))
        ($contract.Name -join ',') | Should -Be 'DeploymentType,SubscriptionId,ResourceGroupName,PreferredLocation,AllowedEntraUserIds'
        ($contract.Type -join ',') | Should -Be 'String,String,String,String[],String[]'
        ($contract.Mandatory -join ',') | Should -Be 'True,True,False,False,False'
        $contract[0].ValidateSet | Should -Be 'subscription,resourcegroup,resourcegroup-with-subscriptionowner'
    }

    It 'keeps the documented shared-deploy-lab.ps1 parameter block' {
        $contract = @(Get-ParamContract (Join-Path $script:Automation 'shared-deploy-lab.ps1'))
        ($contract.Name -join ',') | Should -Be 'SubscriptionId,PreferredLocation,AllowedEntraUserIds'
        ($contract.Type -join ',') | Should -Be 'String,String,String[]'
        ($contract.Mandatory -join ',') | Should -Be 'True,True,False'
    }

    It 'keeps the exact global-event-deploy.ps1 signature the console requires before running it' {
        $contract = @(Get-ParamContract (Join-Path $script:Automation 'global-event-deploy.ps1'))
        ($contract.Name -join ',') | Should -Be 'SubscriptionId,PreferredLocation,AllowedEntraUserIds'
        ($contract.Type -join ',') | Should -Be 'String,String[],String[]'
        ($contract.Mandatory -join ',') | Should -Be 'True,True,False'
    }

    It 'uses only lab-defaults keys from the MicroHack schema, enables the global hook and requests no Copilot seats' {
        $defaults = Get-Content (Join-Path $script:Automation 'lab-defaults.json') -Raw | ConvertFrom-Json -AsHashtable
        $allowed = '$schema', 'Quality', 'groups', 'deploymentType', 'labsPerSubscription', 'preferredLocation',
            'estimatedDailyCostsUsd', 'estimatedSharedDeploymentDailyCostsUsd', 'estimatedGlobalDeploymentDailyCostsUsd', 'contentPreparation'
        foreach ($key in $defaults.Keys) { $key | Should -BeIn $allowed }
        foreach ($key in $defaults.contentPreparation.Keys) {
            $key | Should -BeIn 'variants', 'defaultVariant', 'alwaysRemove', 'variantRemovals', 'variantRenames', 'studentZipExclusions', 'coachZipExclusions', 'banners'
        }
        $defaults.groups | Should -Not -Contain 'GHCPUsers'
        $defaults.groups | Should -Contain 'M365-E5-Users'
        $defaults.deploymentType | Should -Be 'resourcegroup'
        $defaults.estimatedGlobalDeploymentDailyCostsUsd | Should -BeGreaterThan 5
    }

    It 'never asks the region-fallback helper to grant Owner and never signs in or switches context' {
        foreach ($file in 'deploy-lab.ps1', 'global-event-deploy.ps1', 'shared-deploy-lab.ps1') {
            $text = Get-Content (Join-Path $script:Automation $file) -Raw
            $code = ($text -split "`n" | Where-Object { $_ -notmatch '^\s*#' }) -join "`n"
            $code | Should -Not -Match '-RgOwnerEntraObjectIds'
            $code | Should -Not -Match 'Connect-AzAccount|Set-AzContext|az login'
        }
    }
}

Describe 'deploy-lab.ps1: one participant' {
    It 'provisions F2, workspace and Lab 06, leaves only Reader on the group and pauses the capacity' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        $output = Invoke-ParticipantHook $script:P1 'rg-p1'

        $global:FakeCloud.Deployments.Count | Should -Be 1
        $global:FakeCloud.Deployments[0].Kind | Should -Be 'RegionFallback'
        $global:FakeCloud.Deployments[0].Bound | Should -Not -Contain 'RgOwnerEntraObjectIds'
        $capacity = @($global:FakeCloud.Capacities.Values)[0]
        $capacity.State | Should -Be 'Paused'
        @($capacity.Admins) | Should -Be @($global:FakeSpObjectId)

        $workspace = @($global:FakeCloud.Workspaces.Values)
        $workspace.Count | Should -Be 1
        $workspace[0].CapacityId | Should -Be $capacity.FabricId
        $workspace[0].Roles.Count | Should -Be 2
        $participantRole = @($workspace[0].Roles | Where-Object { $_.principal.type -eq 'User' })
        $participantRole.Count | Should -Be 1
        $participantRole[0].role | Should -Be 'Contributor'
        $participantRole[0].principal.id | Should -Be $script:P1
        # Lab 04's Airflow connection signs in as the workspace identity, with Contributor and no more.
        $identityRole = @($workspace[0].Roles | Where-Object { $_.principal.type -eq 'ServicePrincipal' })
        $identityRole.Count | Should -Be 1
        $identityRole[0].principal.id | Should -Be $workspace[0].IdentityId
        $identityRole[0].role | Should -Be 'Contributor'

        Assert-OnlyOwnGroupAccess $script:P1 'rg-p1'

        $credentials = Get-Credential $output
        $credentials.name | Should -Be @('Fabric workspace', 'Fabric workspace URL', 'Fabric workspace role', 'Fabric capacity',
            'Fabric capacity SKU', 'Fabric capacity region', 'Region', 'CosmosAccountName', 'CosmosEndpoint', 'CosmosDatabase',
            'FoundryEndpoint', 'OpenAIEndpoint', 'ChatDeploymentName', 'EmbeddingDeploymentName', 'EmbeddingDimensions')
        ($credentials | Where-Object name -eq 'Fabric workspace').value | Should -Be $workspace[0].DisplayName
        ($credentials | Where-Object name -eq 'Fabric capacity').note | Should -Match 'Paused until your organizers activate it'
        ($credentials | Where-Object name -eq 'Fabric capacity SKU').value | Should -Be 'F2'
        $global:FakeCloud.Deployments[0].Parameters.lab06ParticipantNumber | Should -BeNullOrEmpty
    }

    It 'names the Lab 06 accounts after the participant number and keeps existing accounts on a rerun' {
        New-FakePlatformLab $script:Sub 'rg-labuser-0010' $script:P1
        $output = Invoke-ParticipantHook $script:P1 'rg-labuser-0010'
        $global:FakeCloud.Deployments[0].Parameters.lab06ParticipantNumber | Should -Be '0010'
        ((Get-Credential $output) | Where-Object name -eq 'CosmosAccountName').value | Should -Be 'cosmosdb-fakehash-0010'

        # A group deployed under the earlier naming keeps its accounts: a rerun never builds a second pair.
        New-FakeCloud
        New-FakePlatformLab $script:Sub 'rg-labuser-0011' $script:P2
        Add-FakeResource $script:Sub 'rg-labuser-0011' 'Microsoft.DocumentDB/databaseAccounts' 'cosmosbc-legacy' @{}
        Add-FakeResource $script:Sub 'rg-labuser-0011' 'Microsoft.CognitiveServices/accounts' 'cosmosbc-legacy' @{}
        $output = Invoke-ParticipantHook $script:P2 'rg-labuser-0011'

        $global:FakeCloud.Deployments[0].Kind | Should -Be 'InPlace'
        $credentials = Get-Credential $output
        ($credentials | Where-Object name -eq 'CosmosAccountName').value | Should -Be 'cosmosbc-legacy'
        ($credentials | Where-Object name -eq 'FoundryEndpoint').value | Should -Be 'https://cosmosbc-legacy.services.ai.azure.com'
        $resources = $global:FakeCloud.Groups["$($script:Sub)/rg-labuser-0011"].Resources
        @($resources | Where-Object { $_.type -match '^Microsoft\.(DocumentDB/databaseAccounts|CognitiveServices/accounts)$' }).Count | Should -Be 2
    }

    It 'skips preferred regions without F2 before the helper can recycle the group' {
        New-FakeCloud -F2Regions @('northeurope')
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null
        $global:FakeCloud.Deployments[0].Regions | Should -Be @('northeurope')
    }

    It 'reruns in place, reuses the workspace and role and keeps an activated capacity Active' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null
        $capacity = @($global:FakeCloud.Capacities.Values)[0]
        $capacity.State = 'Active'
        $global:FakeCloud.Calls.Clear()
        $global:FakeCloud.Deployments.Clear()

        $output = Invoke-ParticipantHook $script:P1 'rg-p1'

        $global:FakeCloud.Deployments.Count | Should -Be 1
        $global:FakeCloud.Deployments[0].Kind | Should -Be 'InPlace'
        $capacity.State | Should -Be 'Active'
        @($global:FakeCloud.Calls | Where-Object { $_ -match 'suspend$' }).Count | Should -Be 0
        @($global:FakeCloud.Calls | Where-Object { $_ -eq 'POST /v1/workspaces' }).Count | Should -Be 0
        @($global:FakeCloud.Calls | Where-Object { $_ -match '^POST /v1/workspaces/.+/roleAssignments$' }).Count | Should -Be 0
        @($global:FakeCloud.Calls | Where-Object { $_ -match 'provisionIdentity$' }).Count | Should -Be 0
        @($global:FakeCloud.Workspaces.Values).Count | Should -Be 1
        Assert-OnlyOwnGroupAccess $script:P1 'rg-p1'
        ((Get-Credential $output) | Where-Object name -eq 'Fabric capacity').note | Should -Match 'Active'
    }

    It 'resumes a paused capacity for the update and pauses it again afterwards' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null
        $global:FakeCloud.StatesAtDeploy.Clear()

        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null

        $global:FakeCloud.StatesAtDeploy | Should -Be @('Active')
        @($global:FakeCloud.Capacities.Values)[0].State | Should -Be 'Paused'
    }

    It 'ends paused when the capacity was still resuming as the run started' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null
        $capacity = @($global:FakeCloud.Capacities.Values)[0]
        $capacity.State = 'Resuming'
        $capacity.Then = 'Active'

        $output = Invoke-ParticipantHook $script:P1 'rg-p1'

        $capacity.State | Should -Be 'Paused'
        ((Get-Credential $output) | Where-Object name -eq 'Fabric capacity').note | Should -Match 'Paused until'
    }

    It 'never assigns the workspace to a same-named capacity in another region' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null
        $capacity = @($global:FakeCloud.Capacities.Values)[0]
        $global:FakeCloud.ExtraFabricCapacities.Add(@{ id = [guid]::NewGuid().ToString(); displayName = $capacity.Name; sku = 'F2'
                region = 'North Europe'; state = 'Active' })
        $global:FakeCloud.FabricListDelay = 1

        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null

        @($global:FakeCloud.Workspaces.Values)[0].CapacityId | Should -Be $capacity.FabricId
    }

    It 'publishes nothing and still pauses the capacity when the workspace cannot be created' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        $global:FakeCloud.FailWorkspaceCreate = $true
        $script:output = $null
        { $script:output = Invoke-ParticipantHook $script:P1 'rg-p1' } | Should -Throw '*Service principals can create workspaces*'
        Get-Credential $script:output | Should -BeNullOrEmpty
        @($global:FakeCloud.Capacities.Values)[0].State | Should -Be 'Paused'
    }

    It 'still delivers the lab when the workspace identity for the optional Airflow step cannot be created' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        $global:FakeCloud.FailIdentityProvisioning = $true
        $output = Invoke-ParticipantHook $script:P1 'rg-p1'

        Should -Invoke Write-Warning -ParameterFilter { $Message -match "workspace identity for Lab 04's optional Airflow step" }
        (Get-Credential $output).Count | Should -Be 15
        @($global:FakeCloud.Capacities.Values)[0].State | Should -Be 'Paused'
    }

    It 'fails without credentials when the participant inherits a role it cannot remove' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Add-FakeRoleAssignment '/providers/Microsoft.Management/managementGroups/event' $script:Owner $script:P1 | Out-Null
        $script:output = $null
        { $script:output = Invoke-ParticipantHook $script:P1 'rg-p1' } | Should -Throw '*keeps Azure access beyond read-only*'
        Get-Credential $script:output | Should -BeNullOrEmpty
        @($global:FakeCloud.Capacities.Values).Count | Should -Be 0
    }

    It 'fails without credentials when the participant holds a role through a group' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        $group = '00000000-0000-0000-0000-0000000000cc'
        $global:FakeCloud.GroupMembers[$group] = @($script:P1)
        Add-FakeRoleAssignment "/subscriptions/$($script:Sub)/resourceGroups/rg-other" $script:Owner $group -PrincipalType Group | Out-Null
        $script:output = $null
        { $script:output = Invoke-ParticipantHook $script:P1 'rg-p1' } | Should -Throw "*beyond read-only*(group $group)*"
        Get-Credential $script:output | Should -BeNullOrEmpty
        @($global:FakeCloud.RoleAssignments | Where-Object { $_.properties.principalId -eq $group }).Count | Should -Be 1
    }

    It 'removes direct roles elsewhere in the subscription, including Reader on another participant''s group' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        New-FakePlatformLab $script:Sub 'rg-p2' $script:P2
        Add-FakeRoleAssignment "/subscriptions/$($script:Sub)/resourceGroups/rg-p2" $script:Reader $script:P1 | Out-Null

        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null

        Assert-OnlyOwnGroupAccess $script:P1 'rg-p1'
    }

    It 'keeps participants who share a subscription apart' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        New-FakePlatformLab $script:Sub 'rg-p2' $script:P2
        $first = Get-Credential (Invoke-ParticipantHook $script:P1 'rg-p1')
        $second = Get-Credential (Invoke-ParticipantHook $script:P2 'rg-p2')

        @($global:FakeCloud.Capacities.Keys).Count | Should -Be 2
        @($global:FakeCloud.Workspaces.Values).Count | Should -Be 2
        ($first | Where-Object name -eq 'Fabric workspace').value | Should -Not -Be ($second | Where-Object name -eq 'Fabric workspace').value
        ($first | Where-Object name -eq 'Fabric capacity').value | Should -Not -Be ($second | Where-Object name -eq 'Fabric capacity').value
        foreach ($workspace in $global:FakeCloud.Workspaces.Values) {
            @($workspace.Roles | Where-Object { $_.principal.type -eq 'User' }).Count | Should -Be 1
            @($workspace.Roles | Where-Object { $_.principal.type -ne 'User' } | ForEach-Object { $_.principal.id }) | Should -Be @($workspace.IdentityId)
        }
        Assert-OnlyOwnGroupAccess $script:P1 'rg-p1'
        Assert-OnlyOwnGroupAccess $script:P2 'rg-p2'
    }

    It 'removes subscription Owner for subscription deployments and names the derived group' {
        Add-FakeRoleAssignment "/subscriptions/$($script:Sub)" $script:Owner $script:P1 | Out-Null
        $credentials = Get-Credential (Invoke-ParticipantHook $script:P1 '' 'subscription')

        $group = ($credentials | Where-Object name -eq 'Lab Resource Group').value
        $group | Should -Match '^rg-agentic-data-[0-9a-f]{12}$'
        Assert-OnlyOwnGroupAccess $script:P1 $group
    }

    It 'refuses a participant that is the deploying identity' {
        New-FakePlatformLab $script:Sub 'rg-p1' $global:FakeSpObjectId
        { Invoke-ParticipantHook $global:FakeSpObjectId 'rg-p1' } | Should -Throw '*deploying identity is also a participant*'
    }
}

Describe 'global-event-deploy.ps1: the shared Lab 05 environment' {
    It 'needs no configuration: the content pack as shipped deploys and prepares Lab 05' {
        Get-ChildItem $script:Automation -Filter '*settings*.json' | Should -BeNullOrEmpty
        $output = Invoke-GlobalHook

        $global:FakeCloud.Deployments[0].Kind | Should -Be 'RegionFallback'
        $global:FakeCloud.Deployments[0].Bound | Should -Not -Contain 'RgOwnerEntraObjectIds'
        $parameters = $global:FakeCloud.Lab05Parameters
        $parameters.adminObjectId | Should -Be $global:FakeSpObjectId
        $parameters.adminPrincipalType | Should -Be 'ServicePrincipal'
        $parameters.adminSqlSid | Should -Be '11111111-2222-3333-4444-555555555555'
        @($parameters.participantObjectIds) | Should -Be @($script:P1, $script:P2)

        $global:FakeCloud.Lab05Data.Count | Should -Be 1
        $setup = $global:FakeCloud.Lab05Data[0]
        $setup.PostgresState | Should -Be 'Ready'
        $setup.Administrator.ObjectId | Should -Be $global:FakeSpObjectId
        ($setup.Participants | ForEach-Object { "$($_.Id)=$($_.UserPrincipalName)" }) |
            Should -Be @("$($script:P1)=user-000011@contoso.example", "$($script:P2)=user-000012@contoso.example")
        @($global:FakeCloud.Postgres.Values)[0].State | Should -Be 'Stopped'
        @($global:FakeCloud.Cosmos.Values)[0].FreeTier | Should -BeFalse
        foreach ($participant in $script:P1, $script:P2) {
            $roles = @(Get-FakeParticipantRole $participant)
            $roles.Count | Should -Be 1
            $roles[0].Role | Should -Be $script:Reader
            $roles[0].Scope | Should -Match '/resourceGroups/rg-agentic-data-lab05-[0-9a-f]{12}$'
        }
        $credentials = Get-Credential $output
        $credentials.name | Should -Be @('Lab 05 resource group', 'Lab 05 SQL server', 'Lab 05 SQL database',
            'Lab 05 PostgreSQL host', 'Lab 05 PostgreSQL database', 'Lab 05 Cosmos DB endpoint', 'Lab 05 Cosmos DB database')
        $credentials.value | Should -Not -Match '\.signature|password|secret'
    }

    It 'uses the Cosmos DB free tier only on a subscription that allows it' {
        $global:FakeCloud.QuotaId = 'PayAsYouGo_2014-09-01'
        Invoke-GlobalHook | Out-Null

        $global:FakeCloud.Lab05Parameters.cosmosFreeTier | Should -BeTrue
    }

    It 'keeps every other lab deployable when the Lab 05 data setup fails' {
        Mock Initialize-Lab05Data { throw 'PostgreSQL: cannot sign in' }
        $output = Invoke-GlobalHook

        Should -Invoke Write-Warning -ParameterFilter { $Message -match 'data setup did not finish: PostgreSQL: cannot sign in' }
        @($global:FakeCloud.Postgres.Values)[0].State | Should -Be 'Stopped'
        (Get-Credential $output).Count | Should -Be 7
    }

    It 'keeps each participant''s own group Reader and model access on a rerun' {
        New-FakePlatformLab $script:Sub 'rg-p1' $script:P1
        Invoke-ParticipantHook $script:P1 'rg-p1' | Out-Null

        Invoke-GlobalHook | Out-Null

        $roles = @(Get-FakeParticipantRole $script:P1)
        $roles.Count | Should -Be 3
        @($roles | Where-Object { $_.Role -eq $script:Reader -and $_.Scope -match '/resourceGroups/rg-agentic-data-lab05-' }).Count | Should -Be 1
        @($roles | Where-Object { $_.Scope -like "/subscriptions/$($script:Sub)/resourceGroups/rg-p1*" }).Count | Should -Be 2
    }

    It 'stops a server that a failed first deployment left running and reports the failure' {
        $global:FakeCloud.FailAfterPostgres = $true
        $script:output = $null
        { $script:output = Invoke-GlobalHook } | Should -Throw '*after creating PostgreSQL*'
        Get-Credential $script:output | Should -BeNullOrEmpty
        @($global:FakeCloud.Postgres.Values)[0].State | Should -Be 'Stopped'
    }

    It 'keeps PostgreSQL running on a rerun when the organizers started it' {
        Invoke-GlobalHook | Out-Null
        $server = @($global:FakeCloud.Postgres.Values)[0]
        $server.State = 'Ready'
        $global:FakeCloud.Deployments.Clear()

        Invoke-GlobalHook | Out-Null

        $global:FakeCloud.Deployments[0].Kind | Should -Be 'InPlace'
        $server.State | Should -Be 'Ready'
    }

    It 'starts a stopped server for the update and the data setup, then stops it again' {
        Invoke-GlobalHook | Out-Null
        $global:FakeCloud.StatesAtDeploy.Clear()

        Invoke-GlobalHook @($script:P1, $script:P2, '00000000-0000-0000-0000-000000000013') | Out-Null

        $global:FakeCloud.StatesAtDeploy | Should -Be @('Ready')
        $global:FakeCloud.Lab05Data[1].PostgresState | Should -Be 'Ready'
        $global:FakeCloud.Lab05Data[1].Participants.Count | Should -Be 3
        @($global:FakeCloud.Postgres.Values)[0].State | Should -Be 'Stopped'
    }
}

Describe 'shared-deploy-lab.ps1' {
    It 'registers the participant providers once and creates nothing' {
        $global:FakeCloud.Providers['Microsoft.Fabric'] = 'NotRegistered'
        $global:FakeCloud.Providers['Microsoft.DocumentDB'] = 'NotRegistered'
        $output = & (Join-Path $script:Automation 'shared-deploy-lab.ps1') -SubscriptionId $script:Sub `
            -PreferredLocation 'swedencentral, northeurope' -AllowedEntraUserIds @($script:P1, $script:P2)
        $output | Should -BeNullOrEmpty
        Should -Invoke Write-Warning -Times 0 -Exactly
        $global:FakeCloud.Providers['Microsoft.Fabric'] | Should -Be 'Registered'
        $global:FakeCloud.Providers['Microsoft.DocumentDB'] | Should -Be 'Registered'
        @($global:FakeCloud.Calls | Where-Object { $_ -match '^(PUT|DELETE|PATCH) ' }).Count | Should -Be 0
    }
}
}

Describe 'lab05-data-helpers.ps1' {
    BeforeAll { . (Join-Path $script:Automation 'lab05-data-helpers.ps1') }

    It 'builds the Azure SQL connection string from SqlClient keywords' {
        $connection = [System.Data.SqlClient.SqlConnectionStringBuilder]::new(
            (New-LabSqlConnectionString -Server 'sql-dbai-x.database.windows.net' -Database 'checkoutdb'))
        $connection['Data Source'] | Should -Be 'tcp:sql-dbai-x.database.windows.net,1433'
        $connection['Initial Catalog'] | Should -Be 'checkoutdb'
        $connection['Encrypt'] | Should -BeTrue
        $connection['TrustServerCertificate'] | Should -BeFalse
    }
}
