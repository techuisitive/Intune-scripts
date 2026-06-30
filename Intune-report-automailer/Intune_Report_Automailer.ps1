# ============================================================
# Intune Report Auto Mailer
# ============================================================

$ScriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Path

# ------------------------------------------------------------
# Azure AD App Credentials
# ------------------------------------------------------------

$tenantId     = "1c32ec8f-cfb8-4ac1-afcf-06627b2d2b69"
$clientId     = "407654b7-d6f1-4ec4-b95c-5c0d6237e04c"
$clientSecret = $env:INTUNE_REPORT_SECRET   # store secret in environment variable


# ------------------------------------------------------------
# Logging Configuration
# ------------------------------------------------------------

$EnableLogging = $true

$ScriptDirectory = Split-Path -Parent $MyInvocation.MyCommand.Path

$LogFolder = Join-Path $ScriptDirectory "Logs"

if (!(Test-Path $LogFolder)) {

    New-Item -ItemType Directory -Path $LogFolder | Out-Null
}

$LogFile = Join-Path `
    $LogFolder `
    ("IntuneReportLog_{0}.log" -f (Get-Date -Format "yyyyMMdd"))


# ------------------------------------------------------------
# Log Cleanup
# ------------------------------------------------------------

Get-ChildItem $LogFolder -Filter *.log |
Where-Object {
    $_.CreationTime -lt (Get-Date).AddDays(-30)
} |
Remove-Item -Force


# --------------------------------------------------------
# Function Write-Log
# --------------------------------------------------------

function Write-Log {

    param (
        [string]$Message,
        [string]$Level = "INFO"
    )

    $TimeStamp = Get-Date -Format "yyyy-MM-dd HH:mm:ss"

    $LogMessage = "$TimeStamp [$Level] $Message"

    Write-Host $LogMessage

    if ($EnableLogging) {

        Add-Content `
            -Path $LogFile `
            -Value $LogMessage
    }
}



#-------------------------------------------------------------
# Function Format ManagedDeviceReport
#-------------------------------------------------------------

function Format-ManagedDevicesReport {

    param (
        $Data
    )

    $Results = @()

    foreach ($device in $Data) {

        # --------------------------------------------
        # Hardware Information
        # --------------------------------------------

        $TotalStorageGB   = $null
        $FreeStorageGB    = $null
        $PhysicalMemoryGB = $null

        if ($null -ne $device.hardwareInformation) {

            $hw = $device.hardwareInformation

            if ($hw.totalStorageSpace) {
                $TotalStorageGB = [math]::Round(
                    ($hw.totalStorageSpace / 1GB), 2
                )
            }

            if ($hw.freeStorageSpace) {
                $FreeStorageGB = [math]::Round(
                    ($hw.freeStorageSpace / 1GB), 2
                )
            }

            if ($hw.physicalMemoryInBytes) {
                $PhysicalMemoryGB = [math]::Round(
                    ($hw.physicalMemoryInBytes / 1GB), 2
                )
            }
        }

        # --------------------------------------------
        # Create Clean Flat Object
        # --------------------------------------------

        $obj = [PSCustomObject]@{

            DeviceName           = $device.deviceName
            UserPrincipalName    = $device.userPrincipalName
            OperatingSystem      = $device.operatingSystem
            OSVersion            = $device.osVersion
            ComplianceState      = $device.complianceState
            Manufacturer         = $device.manufacturer
            Model                = $device.model
            SerialNumber         = $device.serialNumber
            LastSyncDateTime     = $device.lastSyncDateTime

            TotalStorageGB       = $TotalStorageGB
            FreeStorageGB        = $FreeStorageGB
            PhysicalMemoryGB     = $PhysicalMemoryGB

            WiFiMacAddress       = $device.wiFiMacAddress
            EthernetMacAddress   = $device.ethernetMacAddress

            OSBuildNumber        = $hw.osBuildNumber
            TPMVersion           = $hw.tpmVersion
            BatteryHealthPercentage = $hw.batteryHealthPercentage
            DeviceFQDN           = $hw.deviceFullQualifiedDomainName
       
        }

        $Results += $obj
    }

    return $Results
}


#-------------------------------------------------------------
# Function Format-ComplianceReport
#-------------------------------------------------------------

function Format-ComplianceReport {

    param (
        $Data
    )

    $Results = @()

    foreach ($device in $Data) {

        $obj = [PSCustomObject]@{

            DeviceName        = $device.deviceName
            UserPrincipalName = $device.userPrincipalName
            ComplianceState   = $device.complianceState
            OperatingSystem   = $device.operatingSystem
            OSVersion         = $device.osVersion
            LastSyncDateTime  = $device.lastSyncDateTime
            ManagementState   = $device.managementState
            OwnerType         = $device.managedDeviceOwnerType
        }

        $Results += $obj
    }

    return $Results
}


# ------------------------------------------------------------
# Load Config File
# ------------------------------------------------------------

$ConfigFile = "$ScriptDirectory\config.json"

if (!(Test-Path $ConfigFile)) {
    Write-Log "Config file not found" -ForegroundColor Red
    exit
}

$config = Get-Content $ConfigFile -Raw | ConvertFrom-Json

# ------------------------------------------------------------
# Reports Folder
# ------------------------------------------------------------

$ExportFolder = Join-Path $ScriptDirectory "Reports"

if (!(Test-Path $ExportFolder)) {
    New-Item -ItemType Directory -Path $ExportFolder | Out-Null
}


# ------------------------------------------------------------
# Get Graph Access Token
# ------------------------------------------------------------

Write-Log "Getting Graph access token..."

try {

    $TokenBody = @{
        Grant_Type    = "client_credentials"
        Scope         = "https://graph.microsoft.com/.default"
        Client_Id     = $ClientId
        Client_Secret = $ClientSecret
    }

    $TokenResponse = Invoke-RestMethod `
        -Uri "https://login.microsoftonline.com/$TenantId/oauth2/v2.0/token" `
        -Method POST `
        -Body $TokenBody `
        -ErrorAction Stop

    $AccessToken = $TokenResponse.access_token

    Write-Log "Access token length: $($AccessToken.Length)"

    if ([string]::IsNullOrWhiteSpace($AccessToken)) {

        Write-Log "Failed to obtain access token. Token is empty." "ERROR"
        exit 1
    }

    Write-Log "Successfully obtained Graph access token."

    $Headers = @{
        Authorization = "Bearer $AccessToken"
        "Content-Type" = "application/json"
    }
}
catch {

    Write-Log "Failed to obtain Graph access token." "ERROR"
    Write-Log $_.Exception.Message "ERROR"

    exit 1
}

# check Intune connectivity

Write-Log "Performing Intune connectivity test..."

try {

    Invoke-RestMethod `
        -Uri "https://graph.microsoft.com/v1.0/deviceManagement/managedDevices?`$top=1" `
        -Headers $Headers `
        -Method Get `
        -ErrorAction Stop | Out-Null

    Write-Log "Intune connectivity test successful."
}
catch {

    Write-Log "Intune connectivity test failed." "ERROR"
    Write-Log $_.Exception.Message "ERROR"

    exit 1
}


# ------------------------------------------------------------
# Sender Mailbox
# ------------------------------------------------------------

$SenderEmail = $config.EmailSettings.SenderEmail

# ------------------------------------------------------------
# Process Reports
# ------------------------------------------------------------

foreach ($report in $config.Reports) {

    # ----------------------------------------------------
    # Skip Disabled Reports
    # ----------------------------------------------------

    if ($report.Enabled -ne $true) {

        Write-Log ""
        Write-Log "Skipping Disabled Report: $($report.ReportName)" "WARNING"
        
        continue
    }


    try {

        Write-Log ""
        Write-Log "Processing Report: $($report.ReportName)" `
            -ForegroundColor Yellow

        $TimeStamp = Get-Date -Format "yyyyMMdd_HHmmss"

        $ExportFile = Join-Path `
            $ExportFolder `
            "$($report.FileName)_$TimeStamp.csv"

        # ----------------------------------------------------
        # Export Report
        # ----------------------------------------------------

        Write-Log "Exporting report..."

        $Response = Invoke-RestMethod `
            -Uri $report.ReportUri `
            -Headers $Headers `
            -Method GET

        switch ($report.ReportType) {

            "ManagedDevices" {

                $FormattedData = Format-ManagedDevicesReport `
                    -Data $Response.value
            }

            "Compliance" {

                $FormattedData = Format-ComplianceReport `
        -Data $Response.value
            }

            default {

                $FormattedData = $Response.value
            }
        }

        #check
        #$FormattedData | Get-Member

        if ($null -eq $FormattedData) {

                 Write-Log "No data returned for report." -ForegroundColor Red
                continue
        }


        #Export
        $FormattedData | Export-Csv `
            -Path $ExportFile `
            -NoTypeInformation `
            -Encoding UTF8


        Write-Log "Report exported successfully."

        if ((Get-Item $ExportFile).Length -eq 0) {

        Write-Log "Report file is empty. Skipping email." "WARNING"

        continue
}


        # ----------------------------------------------------
        # Read Attachment
        # ----------------------------------------------------

        $AttachmentBytes = [System.IO.File]::ReadAllBytes($ExportFile)
        $AttachmentBase64 = [System.Convert]::ToBase64String($AttachmentBytes)

        # ----------------------------------------------------
        # Build Recipients Array
        # ----------------------------------------------------

        $ToRecipients = @()

        foreach ($recipient in $report.Recipients) {

            $ToRecipients += @{
                emailAddress = @{
                    address = $recipient
                }
            }
        }

        # ----------------------------------------------------
        # Email Body
        # ----------------------------------------------------

        $MailBody = @{
            message = @{
                subject = "Intune Report - $($report.ReportName)"

                body = @{
                    contentType = "HTML"
                    content = @"
<html>
<body>
<p>Hello,</p>

<p>Please find attached Intune report:</p>

<b>$($report.ReportName)</b>

<p>Generated on: $(Get-Date)</p>

<p>Regards,<br>
Intune Automation</p>
</body>
</html>
"@
                }

                toRecipients = $ToRecipients

                attachments = @(
                    @{
                        "@odata.type" = "#microsoft.graph.fileAttachment"
                        name = [System.IO.Path]::GetFileName($ExportFile)
                        contentBytes = $AttachmentBase64
                    }
                )
            }

            saveToSentItems = $true
        }

        # ----------------------------------------------------
        # Send Email via Graph
        # ----------------------------------------------------

        Write-Log "Sending email via Graph API..."

        $MailUri = "https://graph.microsoft.com/v1.0/users/$SenderEmail/sendMail"

        Invoke-RestMethod `
            -Uri $MailUri `
            -Headers $Headers `
            -Method POST `
            -Body ($MailBody | ConvertTo-Json -Depth 10)

        Write-Log "Email sent successfully." -ForegroundColor Green
    }

    catch {

        Write-Log ""
        Write-Log "Failed to process report: $($report.ReportName)" `
            -ForegroundColor Red

        Write-Log $_.Exception.Message
    }
}

Write-Log ""
Write-Log "All reports processed."
