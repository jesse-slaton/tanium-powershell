# NOTE: calls the ServiceNow REST API, a web service (not a repository); see INVENTORY.md.

<#
.SYNOPSIS
    Creates ServiceNow incident tickets in bulk from a feed file.

.DESCRIPTION
    Reads a comma-separated feed file (client name, machine name, user name, location) and
    creates one incident per row through the ServiceNow REST API. The tenant names and the
    mail server are not stored in this script: pass them as parameters or set the matching
    environment variables.

.PARAMETER ServiceNowInstance
    Production tenant name, the first label of https://<name>.service-now.com. Defaults to
    the SERVICENOW_INSTANCE environment variable (for example, "example").

.PARAMETER ServiceNowStageInstance
    Stage tenant name. Defaults to the SERVICENOW_STAGE_INSTANCE environment variable
    (for example, "example-dev").

.PARAMETER SmtpServer
    Mail server used to send the ticket list. Defaults to the SERVICENOW_SMTP_SERVER
    environment variable (for example, "smtp.example.com").

.PARAMETER FeedFile
    The feed file. Defaults to ServiceNowTicketFeed.csv next to this script.

.EXAMPLE
    .\BulkSNTix-Package.ps1 -ServiceNowInstance example -ServiceNowStageInstance example-dev -SmtpServer smtp.example.com
#>
[CmdletBinding()]
param(
    [string]$ServiceNowInstance = $env:SERVICENOW_INSTANCE,
    [string]$ServiceNowStageInstance = $env:SERVICENOW_STAGE_INSTANCE,
    [string]$SmtpServer = $env:SERVICENOW_SMTP_SERVER,
    [string]$FeedFile = (Join-Path $PSScriptRoot 'ServiceNowTicketFeed.csv')
)

Clear-Host

$U_EMAIL  = "<user@example.com>"
$USER_SID = "<SNOW_SYS_ID>"        # your user sys_id
$USER_LOC = "<SNOW_SYS_ID>"        # your location sys_id
$CI       = "<SNOW_SYS_ID>"        # your CI sys_id
#$ITIL     = "user@example.com"  #

function Get-ServiceNowTableUri {
    # The tenant label becomes the host of every request, so it must be one DNS label: letters,
    # digits and hyphens only. A dot, slash, at sign, colon or anything else could redirect the
    # credentials to another host or path.
    param ([string]$Instance, [string]$ParameterName)
    if ($Instance -notmatch '\A[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z') {
        throw "$ParameterName is not a valid tenant name: use the first label only (letters, digits and hyphens, no dots, slashes, at signs or colons)."
    }
    return "https://$Instance.service-now.com/api/now/table/incident"
}

function Get-NoMailWarning {
    # A count, never the ticket identifiers, so a CI or endpoint log carries none.
    param ([int]$TicketCount)
    return "No mail server: pass -SmtpServer or set SERVICENOW_SMTP_SERVER. $TicketCount ticket(s) were created; the ticket list is not mailed."
}

#region Feed File Check
Write ""
Write-Host -ForegroundColor GREEN "Service Now Ticket Generator"
Write ""
Write-Host -ForegroundColor Yellow "     The format of the feed csv file should be comma seperated values..."
Write-Host "          Client Name, Machine Name, UserName, Location"
Write ""
Write-Host -ForegroundColor Yellow  "     For Example:"
Write-Host "          ClientName, HOST01, jdoe, SITE01"
Write ""
Write-Host -ForegroundColor RED "  *NOTE*  Service Now Ticket caller is John Doe unless the script is changed manually!!!"
Write ""

$csvfile  = $FeedFile

IF (Test-Path $csvfile) {
    Write-Host -ForegroundColor CYAN "          SUCCESS:  Feed file found, continuing in 5 seconds..."
    Write ""
    Write ""
    Start-Sleep -Seconds 5
} ELSE {
    Write-Host -ForegroundColor RED "          ERROR:  Can't find a feed file!!!"
    Write-Host -ForegroundColor CYAN "          Provide a feed file... $CSVFILE is missing"
    Write ""
    Write ""
    Write-Host "Closing in 10 seconds..."
    Start-Sleep -Seconds 10
    [Environment]::Exit(99)
}
#endregion

#region Service Now Environment Choice
cls
$Title = "Service Now Environment"
$Info  = "Are you creating tickets in a STAGE or PRODUCTION environment?"
Write ""
Write-Host -ForegroundColor GREEN "Service Now Ticket Generator"
Write ""
$options = [System.Management.Automation.Host.ChoiceDescription[]] @("&Stage", "&Production", "&Quit")
[int]$defaultchoice = 2
$opt = $host.UI.PromptForChoice($Title , $Info , $Options,$defaultchoice)
switch($opt) {
    0 {
        Write ""
        Write-Host -ForegroundColor Yellow "     STAGE Selected..."
        $AGROUP   = "<SNOW_SYS_ID>"        # your ticket-group sys_id
        if (-not $ServiceNowStageInstance) {
            Write-Error "No stage tenant: pass -ServiceNowStageInstance or set SERVICENOW_STAGE_INSTANCE."
            [Environment]::Exit(97)
        }
        try { $uri = Get-ServiceNowTableUri -Instance $ServiceNowStageInstance -ParameterName '-ServiceNowStageInstance' }
        catch {
            Write-Error $_.Exception.Message
            [Environment]::Exit(95)
        }
        Write ""
        Write ""
    } 

    1 {
        Write ""
        Write-Host -ForegroundColor Yellow "     PRODUCTION Selected..."
        $AGROUP   = "<SNOW_SYS_ID>"        # your ticket-group sys_id
        if (-not $ServiceNowInstance) {
            Write-Error "No production tenant: pass -ServiceNowInstance or set SERVICENOW_INSTANCE."
            [Environment]::Exit(96)
        }
        try { $uri = Get-ServiceNowTableUri -Instance $ServiceNowInstance -ParameterName '-ServiceNowInstance' }
        catch {
            Write-Error $_.Exception.Message
            [Environment]::Exit(95)
        }
        Write ""
        Write ""
    }

    2 {
        Write-Host -ForegroundColor CYAN "     No Selection made... closing script!!!"
        Write ""
        Start-Sleep -Seconds 10
        [Environment]::Exit(98)
    }
}
#endregion

#region CREDS
function New-Credential{
    $counter = 0
    $more = $true
    while($more){
        if($counter -ge 3){
            Write-Warning -Message ('Take a deep breath and perhaps a break.  You have entered your password {0} times incorrectly' -f $counter)
            Write-Warning -Message ('Please wait until {0} to try again to avoid risking locking yourself out.' -f $((Get-Date).AddMinutes(+15).ToShortTimeString()))
            Start-Sleep -Seconds 30
        }

        # Collect the username and password and store in credential object.
        $Script:userName = Read-Host -Prompt 'Please enter your domain\username'
        $Script:password = Read-Host -AsSecureString -Prompt 'Please enter your password'
         
        try{
            $credential = New-Object System.Management.Automation.PSCredential $userName,$password

            # Build the current domain
            $currentDomain = 'LDAP://{0}' -f $credential.GetNetworkCredential().Domain

            # Get the user\password. The GetNetworkCredential only works for the passwrod because the current user
            # is the one who entered it.  Shouldn't be accessible to anything\one else.
            $Script:userName = $credential.GetNetworkCredential().UserName

            $password2 = $credential.GetNetworkCredential().Password

        }
        catch{
            Write-Warning -Message ('There was a problem with what you entered: {0}' -f $_.exception.message)
            continue
        }

        # Do a quick query against the domain to authenticate the user.
        $dom = New-Object System.DirectoryServices.DirectoryEntry($currentDomain,$userName,$password2)
        # If we get a result back with a name property then we're good to go and we can store the credential.
        if($dom.name){
            Write-Output $credential
            $more = $false
            Remove-Variable password2 -Force
        }
        else{
            $counter++

            Write-Warning -Message ('The password you entered for {0} was incorrect.  Attempts {1}. Please try again.' -f $userName,$counter)
        }
    }
}
#endregion

New-Credential

Start-Sleep -Seconds 5

Write ""
Write-Host -ForegroundColor Green "SUCCESS:  Account & password has been validated..."
Write ""
Write ""
Write-Host -ForeGroundColor YELLOW "     Here are your ticket numbers..."
Write ""

Start-Sleep -Seconds 5

# Build auth header
$base64AuthInfo = [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes(("{0}:{1}" -f $username, ([Runtime.InteropServices.Marshal]::PtrToStringAuto([Runtime.InteropServices.Marshal]::SecureStringToBSTR($Password))))))
Remove-Variable Password -Force

$X = import-csv $csvfile -Header Client, Computer, User, Location
Remove-Variable TicketList -ErrorAction SilentlyContinue
[array]$TicketList = @()

TRY {
    Foreach ($item in $X) {
        $snClient = $Item.Client
        $snPC     = $Item.Computer
        $snUser   = $Item.User
        $snLoc    = $Item.Location

        # Set proper headers
        $headers = New-Object "System.Collections.Generic.Dictionary[[String],[String]]"
        $headers.Add('Authorization',('Basic {0}' -f $base64AuthInfo))
        $headers.Add('Accept','application/json')
        $headers.Add('Content-Type','application/json')

        # Specify endpoint uri
        # Set above in environment logic

        # Specify HTTP method
        $method = "post"


        # Specify request body
        $hash= @{
            "short_description"="[Auto]  PC Hygiene - $snClient";
            "description"="Auto generated Service Now Ticket for Client Remediation  -  $snClient  |  $snPC  |  $snUser  |  $snLoc";
            "caller_id"="$USER_SID";
            "location"="$USER_LOC";
            "u_line_of_business"="NA";
            "category"="Installation";       
            "assignment_group"="$AGROUP";
            "cmdb_ci"="$CI";
            #"u_itil_watch_list"="$ITIL"
        }

        $body = $hash | ConvertTo-Json

        # Send HTTP request
        $response = Invoke-WebRequest -Headers $headers -Method $method -Uri $uri -Body $body

        # Print response
        $R2J = $response | ConvertFrom-Json
        $snOutput = $R2J.result
        $snOutput.number
        $val = $snOutput.number
        $TicketList += $val + "; "
    }

    $TO   = $username + " " + $U_EMAIL
    $FROM = $username + " " + $U_EMAIL
    $Date = Get-Date
    if (-not $SmtpServer) {
        Write-Warning (Get-NoMailWarning -TicketCount @($TicketList).Count)
    } else {
        Send-MailMessage -From $FROM -To $TO -Subject "$SNClient Service Now Tix for $Date" -Body "$TICKETLIST" -SmtpServer $SmtpServer
    }

    Write ""
    Write ""
    Write-Host -ForegroundColor Yellow "SCRIPT COMPLETE... Closing in 30 seconds."

    Start-Sleep -Seconds 30
} CATCH {
    Write-Host -ForegroundColor RED "ERROR:  Debug REST API Section"
} 

