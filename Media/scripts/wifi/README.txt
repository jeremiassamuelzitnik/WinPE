Optional: put exported Wi-Fi profiles (*.xml) in this folder.

netsh wlan export profile name="NetworkName" key=clear folder=.

The files contain the Wi-Fi password in plain text.

WinPE uses them to connect. The new Windows also gets them, unless
"ConfigureWindowsWifi" is false in Win-Install.json.
