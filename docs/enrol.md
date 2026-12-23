# Enrol a Linux machine

Enrolment gives a machine an identity on a BrewMDM server. An enrolled machine does not send its
inventory yet.

You need the [native package](packages.md), root on the machine, a server that supports Linux
enrolment, and an enrolment token from its console.

```sh
sudo brewmdm enrol --server https://mdm.example.com --token-file token.txt
sudo brewmdm status
```

- Write the address as `https://` and the host name in lower case, with nothing after it. Add a port only
  if it is not 443. The machine must trust the server's certificate.
- The token comes from a file or standard input. It cannot be an argument, because other accounts on the
  machine can read those. Delete the file afterwards.
- The device takes the machine's host name unless you give `--name`.
- The command waits while the agent service enrols. If the server does not answer, the service tries again
  for several minutes, so do not restart the machine during that time.
- Only one enrolment runs at a time. A second command is refused and changes nothing.

`brewmdm status` checks that the stored enrolment belongs to this device's key and to the server in the
settings. It does not contact the server, so it cannot tell you that the device was retired there.

## What it stores

| Path | Content |
| --- | --- |
| `/etc/brewmdm/agent.json` | The server address |
| `/var/lib/brewmdm` | The signed enrolment, which the `brewmdm` account owns |
| `/var/lib/brewmdm-identity` | The [device key](packages.md#the-device-key-signer), which only root can read |
| `/run/brewmdm-enrolment` | The token, which only root can read, until the enrolment ends |

The agent never replaces a stored enrolment. If it is damaged, or belongs to another key or server, the
agent reports that and changes nothing. Put back the original file if you have it.

Do not make a machine image after the first enrolment attempt. Each copy would have the same device key,
and the server accepts a key for one active device only.

## Start again

Do this when the machine is a copy of another, when its enrolment or key is lost or damaged, when it moves
to another server, or when an interrupted enrolment used its token. It gives the machine a new identity.

1. In the console, retire the old device if there is one. For a copy, leave the original device alone.
2. On the machine, stop both services and delete the two state directories together:

   ```sh
   sudo systemctl stop brewmdm-agent.service brewmdm-signer.service
   sudo rm -r /var/lib/brewmdm /var/lib/brewmdm-identity
   ```

3. Enrol with a new token.

If only the token was used and the console shows no new device, a new token is enough.
