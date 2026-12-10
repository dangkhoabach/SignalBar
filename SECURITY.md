# Security policy

## Reporting a vulnerability

Please report security issues privately, not in a public issue:

- **GitHub:** Security tab → **Report a vulnerability** on this repository, or
- **Contact form** on [dangkhoabach.vn](https://dangkhoabach.vn), asking for a private channel.

Include the app version (Settings), your macOS version and the steps to reproduce. You will get
a reply within a week. Please give a fix the chance to ship before you disclose the issue
publicly.

## Supported versions

Only the latest release gets security fixes. It reaches you through **Check for Updates…**.

## Scope

In scope:

- **Server Manager:** running anything on a remote server beyond the per-server allowlist,
  injecting into the commands it builds, accepting a changed host key without asking, or
  reading the SSH credentials it stores in the Keychain.
- **Firewall:** a firewall command other than the one the form showed, a change made on a
  server whose Firewall tab is off or view only, a change the lockout check should have refused,
  or the sudo password reaching anything but sudo's standard input (a command line, a file, the
  activity log or an export).
- **Exports:** a server export that carries a credential.
- **Email reports:** using the relay to send mail to an address that was not verified, or
  reading the verification token.
- **Webhooks and checks:** a crafted response from a monitored site or webhook that makes the
  app run code or write outside its own data.
- **Network:** scanning outside the subnets you added or outside private address ranges,
  writing to a router, switch or DHCP server, reading a file over SSH other than an allowlisted
  lease file, accepting a changed router certificate without asking, or leaking the SNMP or
  router credentials it stores in the Keychain.
- **Connection:** sending anything to the public address lookups (Cloudflare, OpenDNS,
  RIPEstat, Akamai) beyond what is needed to find the address and its network, making those
  lookups while they are turned off, or reading the Mac's location.
- **Tools:** any tool running without being started, a port check sending more than a TCP
  handshake, or input that makes `whois` run anything other than a lookup.
- **Updates:** installing an update that is not signed with the release key.

Out of scope:

- A Mac that is already compromised, or someone using it while it is unlocked.
- The availability of `api.dangkhoabach.vn` itself (report abuse of it through the contact
  form).
