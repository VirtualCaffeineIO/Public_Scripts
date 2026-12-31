# The setup as a window. Draws whatever is in the question table of PkiSetup.ps1, one page at
# a time. Windows only: it uses WPF, which is part of Windows and of PowerShell on Windows.

function New-PkiText {
    param([string]$Text, [int]$Size = 13, [string]$Colour = '#1F2A33', [switch]$Bold, [string]$Margin = '0,0,0,0')
    $block = New-Object System.Windows.Controls.TextBlock
    $block.Text         = $Text
    $block.FontSize     = $Size
    $block.Foreground   = $Colour
    $block.TextWrapping = 'Wrap'
    $block.Margin       = $Margin
    if ($Bold) { $block.FontWeight = 'SemiBold' }
    $block
}

function New-PkiWindow {
    # Builds the window for some of the pages. Returns the state it works on. Finish is the text
    # of the last button, or code that gives it, because it can depend on the answers.
    param([Parameter(Mandatory)][string[]]$Pages, $Finish = 'Next', [string]$SourcePath)
    Add-Type -AssemblyName PresentationFramework, PresentationCore, WindowsBase
    [xml]$layout = @'
<Window xmlns="http://schemas.microsoft.com/winfx/2006/xaml/presentation"
        xmlns:x="http://schemas.microsoft.com/winfx/2006/xaml"
        Title="PKI setup" Width="960" Height="720" MinWidth="760" MinHeight="520"
        WindowStartupLocation="CenterScreen" Background="#FFFFFF" FontFamily="Segoe UI">
  <Grid Background="#FFFFFF">
    <Grid.ColumnDefinitions><ColumnDefinition Width="220"/><ColumnDefinition Width="*"/></Grid.ColumnDefinitions>
    <Border Background="#0F1A24">
      <StackPanel Margin="20,24,12,12">
        <TextBlock Text="PKI setup" FontSize="20" FontWeight="SemiBold" Foreground="#E9EEF2" Margin="0,0,0,6"/>
        <TextBlock x:Name="Way" FontSize="12" Foreground="#7CC4DE" TextWrapping="Wrap" Margin="0,0,0,16"/>
        <StackPanel x:Name="Steps"/>
      </StackPanel>
    </Border>
    <Grid Grid.Column="1">
      <Grid.RowDefinitions><RowDefinition Height="Auto"/><RowDefinition Height="*"/><RowDefinition Height="Auto"/></Grid.RowDefinitions>
      <TextBlock x:Name="Heading" FontSize="22" FontWeight="SemiBold" Foreground="#1F2A33" Margin="28,24,28,8"/>
      <ScrollViewer x:Name="Scroller" Grid.Row="1" VerticalScrollBarVisibility="Auto">
        <StackPanel x:Name="Body" Margin="28,4,28,16"/>
      </ScrollViewer>
      <Border Grid.Row="2" BorderBrush="#D5DCE1" BorderThickness="0,1,0,0">
        <DockPanel Margin="28,14,28,16" LastChildFill="True">
          <Button x:Name="NextButton" DockPanel.Dock="Right" MinWidth="110" Padding="14,7" IsDefault="True" Background="#1F6F8F" Foreground="#FFFFFF" BorderThickness="0"/>
          <Button x:Name="BackButton" DockPanel.Dock="Right" MinWidth="90" Padding="14,7" Margin="0,0,10,0" Content="Back"/>
          <Button x:Name="StopButton" DockPanel.Dock="Left" MinWidth="90" Padding="14,7" IsCancel="True" Content="Cancel"/>
          <TextBlock x:Name="Message" Foreground="#A32020" TextWrapping="Wrap" VerticalAlignment="Center" Margin="14,0"/>
        </DockPanel>
      </Border>
    </Grid>
  </Grid>
</Window>
'@
    $window = [System.Windows.Markup.XamlReader]::Load((New-Object System.Xml.XmlNodeReader $layout))
    $script:Ui = @{
        Window = $window; Only = $Pages; Finish = $Finish; Source = $SourcePath; Page = ''; Done = $false; Drawing = $false; Busy = $false; Stop = $false; Leave = $false; Note = $null; Closed = $false; Controls = @{}; Errors = @{}
    }
    foreach ($name in 'Steps', 'Way', 'Heading', 'Scroller', 'Body', 'NextButton', 'BackButton', 'StopButton', 'Message') { $script:Ui[$name] = $window.FindName($name) }
    $script:Ui.NextButton.Add_Click({ Step-PkiPage 1 })
    $script:Ui.BackButton.Add_Click({ Step-PkiPage -1 })
    # While Azure is being read, Cancel stops the reading and stays, and the cross stops it and
    # closes the window.
    $script:Ui.StopButton.Add_Click({ if ($script:Ui.Busy) { $script:Ui.Stop = $true } else { $script:Ui.Window.Close() } })
    $window.Add_Closing({ if ($script:Ui.Busy) { $_.Cancel = $true; $script:Ui.Stop = $true; $script:Ui.Leave = $true } })
    $window.Add_Closed({ $script:Ui.Closed = $true })
    Show-PkiPage (Get-PkiWindowPage)[0]
}

function Get-PkiWindowPage {
    $pages = @(Get-PkiPage -Name $script:Ui.Only)
    if ($script:Ui.Only -contains 'Check your answers') { $pages += 'Check your answers' }
    , $pages
}

function Show-PkiPage {
    param([Parameter(Mandatory)][string]$Name)
    $ui = $script:Ui
    $ui.Drawing = $true
    try {
        $ui.Page = $Name
        $ui.Controls.Clear()
        $ui.Errors.Clear()
        $ui.Body.Children.Clear()
        $ui.Steps.Children.Clear()
        $ui.Message.Text = ''
        $ui.Heading.Text = $Name
        $ui.Way.Text = "$(Get-PkiWayText)"
        $pages = Get-PkiWindowPage
        foreach ($page in $pages) {
            $colour = '#8FA3B1'
            if ($page -eq $Name) { $colour = '#FFFFFF' }
            [void]$ui.Steps.Children.Add((New-PkiText -Text $page -Colour $colour -Bold:($page -eq $Name) -Margin '0,0,0,10'))
        }
        $ui.BackButton.IsEnabled = [array]::IndexOf($pages, $Name) -gt 0
        $ui.NextButton.IsEnabled = $true
        $ui.StopButton.IsEnabled = $true
        $ui.NextButton.Content   = 'Next'
        if ($Name -eq $pages[-1]) {
            $ui.NextButton.Content = $ui.Finish
            if ($ui.Finish -is [scriptblock]) { $ui.NextButton.Content = & $ui.Finish }
        }
        if ($Name -eq 'Check your answers') { Add-PkiReview } else { foreach ($question in Get-PkiPageQuestion $Name) { Add-PkiControl $question } }
        $ui.Scroller.ScrollToTop()
    } finally { $ui.Drawing = $false }
}

function Add-PkiControl {
    # One question: a heading, an explanation, something to answer with, room for a problem.
    param([Parameter(Mandatory)][hashtable]$Question)
    $ui    = $script:Ui
    $value = Get-PkiAnswer $Question.Key
    $panel = New-Object System.Windows.Controls.StackPanel
    $panel.Margin = '0,0,0,18'

    if ($Question.Type -eq 'YesNo') {
        $box = New-Object System.Windows.Controls.CheckBox
        $box.Content   = New-PkiText -Text $Question.Label -Bold
        $box.IsChecked = [bool]$value
        $box.Tag       = $Question.Key
        $box.Add_Click({ Set-PkiAnswer $this.Tag ([bool]$this.IsChecked) })
        [void]$panel.Children.Add($box)
        if ($Question.Help) { [void]$panel.Children.Add((New-PkiText -Text $Question.Help -Size 12 -Colour '#5A6B78' -Margin '20,3,0,0')) }
        $ui.Controls[$Question.Key] = $box
        [void]$ui.Body.Children.Add($panel)
        return
    }

    $label = $Question.Label
    if ($Question.Optional) { $label += ' (optional)' }
    [void]$panel.Children.Add((New-PkiText -Text $label -Bold))
    if ($Question.Help) { [void]$panel.Children.Add((New-PkiText -Text $Question.Help -Size 12 -Colour '#5A6B78' -Margin '0,3,0,0')) }

    if ($Question.Type -eq 'Choice') {
        $options = @(Get-PkiOption $Question)
        if ($options.Count -le 3 -and -not $Question.OtherAllowed -and $Question.Options -isnot [scriptblock]) {
            foreach ($option in $options) {
                $radio = New-Object System.Windows.Controls.RadioButton
                $radio.Content   = New-PkiText -Text $option.Text
                $radio.GroupName = $Question.Key
                $radio.Margin    = '0,8,0,0'
                $radio.IsChecked = "$($option.Value)" -eq "$value"
                $radio.Tag       = @{ Key = $Question.Key; Value = $option.Value }
                $radio.Add_Click({ Set-PkiAnswer $this.Tag.Key $this.Tag.Value; Show-PkiPage $script:Ui.Page })
                [void]$panel.Children.Add($radio)
            }
        } else {
            $list = New-Object System.Windows.Controls.ComboBox
            $list.Margin  = '0,7,0,0'
            $list.Padding = '8,6'
            $list.Tag     = $Question.Key
            foreach ($option in $options) {
                $item = New-Object System.Windows.Controls.ComboBoxItem
                $item.Content = $option.Text
                $item.Tag     = $option.Value
                [void]$list.Items.Add($item)
                if ("$($option.Value)" -eq "$value") { $list.SelectedItem = $item }
            }
            if ($Question.OtherAllowed) {
                $list.IsEditable = $true
                $list.Text       = "$value"
            } else {
                $list.Add_SelectionChanged({
                        if ($script:Ui.Drawing -or -not $this.SelectedItem) { return }
                        Set-PkiAnswer $this.Tag $this.SelectedItem.Tag
                        Show-PkiProblem $this.Tag ''
                        $script:Ui.Message.Text = ''
                        Update-PkiProposal -Except $this.Tag
                    })
            }
            if (-not $options) { [void]$panel.Children.Add((New-PkiText -Text 'This subscription has none.' -Colour '#A32020' -Margin '0,6,0,0')) }
            $ui.Controls[$Question.Key] = $list
            [void]$panel.Children.Add($list)
        }
    } else {
        $box = New-Object System.Windows.Controls.TextBox
        $box.Text     = "$value"
        $box.FontSize = 13
        $box.Margin   = '0,7,0,0'
        $box.Padding  = '8,6'
        $box.Tag      = $Question.Key
        $box.Add_TextChanged({
                if ($script:Ui.Drawing) { return }
                Set-PkiAnswer $this.Tag $this.Text
                Show-PkiProblem $this.Tag ''
                $script:Ui.Message.Text = ''
                Update-PkiProposal -Except $this.Tag
            })
        $ui.Controls[$Question.Key] = $box
        [void]$panel.Children.Add($box)
    }
    $problem = New-PkiText -Text '' -Size 12 -Colour '#A32020' -Margin '0,4,0,0'
    $problem.Visibility = 'Collapsed'
    $ui.Errors[$Question.Key] = $problem
    [void]$panel.Children.Add($problem)
    [void]$ui.Body.Children.Add($panel)
}

function Show-PkiProblem {
    param([string]$Key, [string]$Text)
    $block = $script:Ui.Errors[$Key]
    if (-not $block) { return }
    $block.Text       = $Text
    $block.Visibility = 'Visible'
    if (-not $Text) { $block.Visibility = 'Collapsed' }
}

function Update-PkiProposal {
    # Proposals on this page follow what is being typed, until someone changes them.
    param([string]$Except)
    $script:Ui.Drawing = $true
    try {
        foreach ($key in @($script:Ui.Controls.Keys)) {
            $control = $script:Ui.Controls[$key]
            if ($key -eq $Except -or $script:Setup.Given.ContainsKey($key) -or $control -isnot [System.Windows.Controls.TextBox]) { continue }
            $control.Text = "$(Get-PkiAnswer $key)"
            Show-PkiProblem $key ''
        }
    } finally { $script:Ui.Drawing = $false }
}

function Add-PkiReview {
    # Everything that was answered, page by page, and anything the scripts would refuse.
    $ui = $script:Ui
    foreach ($page in Get-PkiPage) {
        [void]$ui.Body.Children.Add((New-PkiText -Text $page -Size 14 -Bold -Colour '#1F6F8F' -Margin '0,10,0,4'))
        foreach ($question in Get-PkiPageQuestion $page) {
            $row = New-Object System.Windows.Controls.Grid
            foreach ($width in '1*', '1.2*') {
                $column = New-Object System.Windows.Controls.ColumnDefinition
                $column.Width = [System.Windows.GridLength](New-Object System.Windows.GridLengthConverter).ConvertFromString($width)
                $row.ColumnDefinitions.Add($column)
            }
            $left  = New-PkiText -Text $question.Label -Size 12 -Colour '#5A6B78' -Margin '0,3,12,3'
            $right = New-PkiText -Text (Get-PkiAnswerText $question) -Size 12 -Margin '0,3,0,3'
            [System.Windows.Controls.Grid]::SetColumn($right, 1)
            [void]$row.Children.Add($left)
            [void]$row.Children.Add($right)
            [void]$ui.Body.Children.Add($row)
        }
    }
    if (Test-PkiOnAzure) {
        $ui.Body.Children.Insert(0, (New-PkiText -Text 'After this page the window closes, and the PowerShell window goes on: it asks for the passwords and for a last yes before anything is created or changed.' -Colour '#5A6B78' -Margin '0,0,0,6'))
    }
    $problems = @(Get-PkiSetupProblem -Path $ui.Source)
    if ($problems) {
        $ui.NextButton.IsEnabled = $false
        $ui.Message.Text = 'Not ready yet. Go back and correct what is listed at the top.'
        for ($i = $problems.Count - 1; $i -ge 0; $i--) { $ui.Body.Children.Insert(0, (New-PkiText -Text $problems[$i] -Colour '#A32020' -Margin '0,0,0,6')) }
    }
}

function Wait-PkiWindow {
    # Lets the window work for a moment while something runs beside it.
    param([int]$Seconds)
    $ui = $script:Ui
    if ($ui.Note -and $Seconds -ge 3) { $ui.Note.Text = "$Seconds seconds so far. Cancel stops it." }
    $ui.Window.Dispatcher.Invoke([Action] { }, [System.Windows.Threading.DispatcherPriority]::Background)
    Start-Sleep -Milliseconds 100
    $ui.Stop
}

function Show-PkiBusy {
    # Says what is being read.
    param([Parameter(Mandatory)][string]$Text)
    $ui = $script:Ui
    $ui.Busy = $true
    $ui.Controls.Clear()
    $ui.Errors.Clear()
    $ui.Body.Children.Clear()
    $ui.Message.Text = ''
    $ui.Heading.Text = 'One moment'
    foreach ($button in $ui.NextButton, $ui.BackButton) { $button.IsEnabled = $false }
    [void]$ui.Body.Children.Add((New-PkiText -Text $Text -Bold))
    $ui.Note = New-PkiText -Text 'This can take up to a minute.' -Colour '#5A6B78' -Margin '0,6,0,0'
    [void]$ui.Body.Children.Add($ui.Note)
    $ui.Window.Dispatcher.Invoke([Action] { }, [System.Windows.Threading.DispatcherPriority]::Background)
}

function Step-PkiPage {
    param([int]$Direction)
    $ui = $script:Ui
    if ($Direction -gt 0 -and $ui.Page -ne 'Check your answers') {
        $first = $null
        foreach ($question in Get-PkiPageQuestion $ui.Page) {
            $control = $ui.Controls[$question.Key]
            # A list you can also type in tells nobody when it changes.
            if ($question.OtherAllowed -and $control) { Set-PkiAnswer $question.Key $control.Text }
            $problem = "$(Get-PkiAnswerProblem $question)"
            Show-PkiProblem $question.Key $problem
            if ($problem -and -not $first) { $first = $question.Key }
        }
        if ($first) {
            $ui.Message.Text = 'Some answers need attention.'
            if ($ui.Controls[$first]) { [void]$ui.Controls[$first].Focus(); $ui.Controls[$first].BringIntoView() }
            return
        }
    }
    $ui.Window.Cursor = [System.Windows.Input.Cursors]::Wait
    if ($Direction -gt 0) {
        $here = $ui.Page
        $ui.Stop = $false
        $script:Setup.Progress = { param($Text) Show-PkiBusy $Text }
        $script:Setup.Wait     = { param($Seconds) Wait-PkiWindow $Seconds }
        try { Complete-PkiPage $here }
        catch {
            $said = $_.Exception.Message
            $ui.Busy = $false
            if ($ui.Leave) { $ui.Window.Close(); return }
            Show-PkiPage $here
            $ui.Message.Text = $said
            $ui.Window.Cursor = $null
            return
        } finally { $ui.Busy = $false; $script:Setup.Progress = $null; $script:Setup.Wait = $null }
        # A sign-in in between can leave another window in front.
        [void]$ui.Window.Activate()
    }
    $pages = Get-PkiWindowPage
    $next  = [array]::IndexOf($pages, $ui.Page) + $Direction
    if ($next -ge $pages.Count) { $ui.Done = $true; $ui.Window.Close(); return }
    if ($next -lt 0) { $ui.Window.Cursor = $null; return }
    try { Show-PkiPage $pages[$next] }
    catch { $ui.Message.Text = $_.Exception.Message }
    finally { $ui.Window.Cursor = $null }
}

function Read-PkiWindow {
    # Shows some of the pages. True when the operator went through to the end.
    param([Parameter(Mandatory)][string[]]$Pages, $Finish = 'Next', [string]$SourcePath)
    New-PkiWindow -Pages $Pages -Finish $Finish -SourcePath $SourcePath
    [void]$script:Ui.Window.Activate()
    [void]$script:Ui.Window.ShowDialog()
    $script:Ui.Done
}
