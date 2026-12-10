# Firewall

The Firewall tab of a server in the Server Manager shows its UFW rules and fail2ban bans, and
changes them through a form. There is no command box: every command is built from checked
fields, and the sheet shows the exact command before it runs.

## Turning it on

The tab is off for every server until you turn it on for that server:

| Access | What it allows |
|---|---|
| Off (default) | Nothing is read. The tab explains the feature and offers to turn it on. |
| View only | Status, default policies, rules and bans. |
| View and change | Add, edit and delete rules, unban an address, turn UFW on or off. |

**Alert on changes made elsewhere** (off by default) checks the server every 5 minutes without
sudo, and alerts when UFW is turned off or the rule files change when SignalBar didn't change
them. The tab then marks the new rules and lists the ones that went away.

A server export doesn't carry the access level or the sudo setting: an imported server starts
with the tab off.

## sudo

Reading the rule files and changing them needs root. Each server has a sudo setting in its edit
sheet:

- **No password needed**: commands run as `sudo -n …`, so a server that asks for a password
  fails at once instead of waiting. To let SignalBar read without a password and nothing else,
  the tab's menu copies this sudoers line (exact commands, no wildcard):

  ```
  deploy ALL=(root) NOPASSWD: /usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules, /usr/bin/fail2ban-client banned
  ```

  Changes need `/usr/sbin/ufw` without a password, which is close to full root: prefer the
  password setting for a server you change from SignalBar.
- **Asks for a password**: the sudo password is stored in the Keychain with the server's other
  credentials and deleted with the server. Commands run as `sudo -S -p '<marker>' …`; when the
  marker appears on standard error, the password is written once to the command's standard
  input. It is never part of a command line, a file, the activity log or an export. If sudo
  asks a second time, the password was wrong: the command is abandoned, the stored password is
  deleted and you are asked to enter it again, so a stale password costs one failed attempt,
  not three. Sending the password needs macOS 15 or later.

The same setting applies to the older sudo actions (restarting a service, reloading nginx).

## What runs on the server

Reading, over one SSH connection:

1. A fixed `/bin/sh` script, without sudo: `$SSH_CONNECTION`, which of `ufw`, `firewall-cmd`,
   `fail2ban-client`, `systemd-run` and the Docker socket exist, the `ENABLED`, `IPV6` and
   default policy lines of `/etc/ufw/ufw.conf` and `/etc/default/ufw`, the modification time and
   size of the two rule files, and the app profiles in `/etc/ufw/applications.d`.
2. `sudo /usr/bin/cat /etc/ufw/user.rules /etc/ufw/user6.rules`: the rules are read from their
   `### tuple ###` lines, not from `ufw status`, whose columns are fixed-width and translated.
3. `sudo /usr/bin/fail2ban-client banned`, when fail2ban is installed.

Changes, in full ufw syntax:

```
ufw [prepend | insert N] allow|deny|reject|limit [proto tcp|udp] from <address> to any [port <ports> | app '<profile>'] [comment '<text>']
ufw delete allow|deny|reject|limit [proto tcp|udp] from <address> to any [port <ports> | app '<profile>']
ufw --force enable | ufw --force disable
fail2ban-client unban <address>
```

Ports are 1–65535, a list or a range (at most 15 slots, a range counting as two; a list or a
range needs TCP or UDP). Addresses are parsed and written back in canonical form. A comment is
at most 100 characters, may be Vietnamese, and can't contain an apostrophe or a line break.
An app profile must be one the server has.

## How a change is made

On one SSH connection:

1. The rules are read again. If they differ from the ones on screen, nothing runs and the tab
   shows the server's current rules.
2. The change is simulated on those rules (see below).
3. The command runs.
4. The rules are read again and compared with what the change should have done.
5. The activity log records the change with the rules before and after.

A delete is by rule content, never by number, so it removes that rule or nothing. An edit that
changes the port, protocol or source adds the new rule at the old one's place first and deletes
the old one after: a failure in between leaves one rule too many, never one missing. An edit of
only the action or the comment updates the rule in place.

After a change, the tab offers **Undo** while it is still showing the rules it produced.

## Not locking yourself out

SignalBar works out whether a new SSH connection from this Mac would get in, from the address
and port the server sees in `$SSH_CONNECTION` (right through a VPN, NAT or a forwarded port).
The first matching rule decides; with none, the default incoming policy does. A rule tied to an
interface or a source port is assumed not to let you in, and assumed to block you.

- A change that turns "gets in" into "blocked" is refused before anything runs. The row whose
  rule lets SignalBar in is labelled **Your SSH**.
- A change that touches SSH from this Mac, or turns UFW on, runs with a safety net: the two rule
  files are copied and a transient systemd timer (`signalbar-firewall-revert`, 120 seconds) is
  started that copies them back and reloads ufw (or turns it off again). After the change,
  SignalBar opens a **second** SSH connection; if it gets in, the timer is stopped, and if it
  doesn't, the rules are put back at once over the first one.
- If the rules read back would block this Mac anyway, the change is undone over the connection
  still open.
- When SSH would only get in through a rule for one address, the form warns that a new address
  at your provider would leave you out.

Turning UFW on or off asks you to type the server's name.

What the simulation doesn't see: `before.rules` and `after.rules`, fail2ban itself, your
provider's firewall, and Docker, whose published ports bypass UFW (the tab says so when the
server has Docker).

## Your address changed

The Connection tab keeps a history of this Mac's public addresses. When the address changes,
SignalBar looks through the rules it last read on every server for rules whose source is the
old address, and sends one notification. In the tab those rules are marked **Old IP**, and their
menu offers to let the current address in instead (new rule first, old one deleted after). If
the SSH rule itself was tied to the old address, SignalBar can't reach the server any more:
change it from the provider's console.

## Not supported

firewalld, nftables or iptables rules written by hand, outgoing and routed rules (shown, locked),
ICMP, banning an address by hand, and editing fail2ban jails. Rules SignalBar can't express are
listed with a lock and left to be changed on the server.

## Testing

`SignalBarCore/Tests/FirewallLab` is a throwaway Ubuntu container with systemd, sshd, ufw and
fail2ban. The live tests only run against it:

```zsh
eval "$(scripts/firewall-lab.sh)"
swift test --package-path SignalBarCore --filter FirewallLabTests
TEST_RUNNER_SIGNALBAR_FIREWALL_LAB=$SIGNALBAR_FIREWALL_LAB \
TEST_RUNNER_SIGNALBAR_FIREWALL_LAB_KEY=$SIGNALBAR_FIREWALL_LAB_KEY \
  xcodebuild test -project SignalBar.xcodeproj -scheme SignalBarApp -destination 'platform=macOS' \
  -only-testing:SignalBarAppTests/FirewallViewModelLabTests
docker rm -f signalbar-firewall-lab
```
