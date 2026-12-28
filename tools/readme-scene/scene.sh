#!/bin/sh
# The demo state: real dia-browser-use tool calls, made by this script for two agents.
set -u
L=$HOME/DiaLab2; C=$L/bin/cli
cl() { DIA_BROWSER_USE_AGENT=claude-code $C "$@"; }
cx() { DIA_BROWSER_USE_AGENT=codex-mcp-client $C "$@"; }
ref() { grep "$1" | head -1 | sed -E 's/.*\[(e[0-9]+)\].*/\1/'; }
OTHER=$($L/bin/h '{"cmd":"spacetabs","all":true}' | jq -r '.res[] | select(.shown|not) | .space' | head -1)
# Work, where the user is. Claude: the store listing, in the user's own tab.
T=$(cl tabs_list --query "Acme Console" | jq '.[0].tabId'); cl work_on_tab --tabId $T >/dev/null
S=$(cl snapshot --tabId $T --intent "Reading CHANGELOG.md")
cl type --tabId $T --ref $(echo "$S" | ref 'textbox "Promotional') --text "Read your notes offline, see who changed a shared note, and search inside PDFs." --clear >/dev/null
cl type --tabId $T --ref $(echo "$S" | ref "textbox \"What's new") --text "- Offline mode: notes you open on your phone stay readable without a connection." --intent "Filling in What's new" >/dev/null
# Claude: reads Reddit in tabs of its own, and adds the requests to the user's ideas board.
R1=$(cl tab_open --url "https://www.reddit.com/r/ObsidianMD/top/?t=month" | jq .tabId)
R2=$(cl tab_open --url "https://www.reddit.com/r/ObsidianMD/comments/1yp4oaa/" | jq .tabId)
I=$(cl tabs_list --query "New idea" | jq '.[0].tabId'); cl work_on_tab --tabId $I >/dev/null
S=$(cl snapshot --tabId $I --intent "Adding a request")
cl type --tabId $I --ref $(echo "$S" | ref 'textbox "Title') --text "Filter community plugins by mobile support" --intent "Adding a request from Reddit" >/dev/null
sleep 3; cl snapshot --tabId $R1 --intent "Reading reddit.com" >/dev/null; cl snapshot --tabId $R2 --intent "Copying a quote" >/dev/null
# Codex: deploy settings, and a test of the signup flow.
V=$(cx tab_open --url http://127.0.0.1:4310/cloud | jq .tabId); sleep 1
S=$(cx snapshot --tabId $V --intent "Opening the project settings")
cx type --tabId $V --ref $(echo "$S" | ref 'textbox "KEY') --text CHECKOUT_V2 >/dev/null
cx type --tabId $V --ref $(echo "$S" | ref 'textbox "Value') --text true --intent "Adding CHECKOUT_V2" >/dev/null
U=$(cx tab_open --url http://127.0.0.1:4310/signup | jq .tabId); sleep 1
S=$(cx snapshot --tabId $U --intent "Testing the signup flow")
cx type --tabId $U --ref $(echo "$S" | ref 'textbox "Full name') --text "Test User" >/dev/null
cx type --tabId $U --ref $(echo "$S" | ref 'textbox "Work email') --text "test@example.com" >/dev/null
cx click --tabId $U --ref $(echo "$S" | ref 'button "Continue') >/dev/null; sleep 1
cx screenshot --tabId $U >/dev/null; cx snapshot --tabId $U --intent "Screenshot of a bug" >/dev/null
# The other space, which the user is not looking at. Claude: a return request that stops at the sign-in.
P=$(cl open_in_space --space "$OTHER" --url http://127.0.0.1:4310/store/return | jq .tabId); sleep 1.5
S=$(cl snapshot --tabId $P --intent "Filling in the return form")
cl type --tabId $P --ref $(echo "$S" | ref 'textbox "Order') --text "A-482913" >/dev/null
cl type --tabId $P --ref $(echo "$S" | ref 'textbox "Reason') --text "The left ear cup stopped working after a week." >/dev/null
cl type --tabId $P --ref $(echo "$S" | ref 'textbox "Email') --text "me@example.com" >/dev/null
cl click --tabId $P --ref $(echo "$S" | ref 'button "Continue') | jq -r '.needsUser // .' | cut -c1-50
# Codex: sums up the top threads in the other space.
Q=$(cx open_in_space --space "$OTHER" --url "https://news.ycombinator.com/best" | jq .tabId); sleep 3
cx snapshot --tabId $Q --intent "Summing up the top threads" >/dev/null
DIA_BROWSER_USE_AGENT=x $C status | jq -c '[.lines[] | [.agent,.line]]'
