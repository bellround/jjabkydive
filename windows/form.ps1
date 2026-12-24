# A small native window for test_windows.py.
Add-Type -AssemblyName System.Windows.Forms
$form = New-Object Windows.Forms.Form -Property @{ Text = 'jj form'; Width = 460; Height = 420; StartPosition = 'Manual'; Left = 40; Top = 60 }
function Add($type, $name, $top, $height, $text) {
    $c = New-Object "Windows.Forms.$type" -Property @{ Left = 20; Top = $top; Width = 380; Height = $height; AccessibleName = $name; Text = $text }
    $form.Controls.Add($c); $c
}
$name = Add TextBox 'name' 20 24 ''
$memo = Add TextBox 'memo' 60 80 ''; $memo.Multiline = $true; $memo.Height = 80; $memo.AcceptsReturn = $true
$secret = Add TextBox 'secret' 150 24 ''; $secret.UseSystemPasswordChar = $true
$check = Add CheckBox 'private' 190 24 'private'
$save = Add Button 'save' 230 30 'save'
$result = Add Label 'result' 280 60 'nothing yet'
$result.AccessibleName = $null
$save.Add_Click({ $result.Text = 'saved ' + $name.Text + ' / ' + $memo.Text.Replace("`r`n", '+') + ' / ' + $check.Checked })
[Windows.Forms.Application]::Run($form)
