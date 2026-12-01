# Security

Please report a suspected vulnerability privately through GitHub's
**Security > Report a vulnerability** page for this repository. Do not include
private transcript text, audio, credentials, or full diagnostic logs in a
public issue.

Shepot does not require an account or cloud transcription service. Releases
are signed with Developer ID and notarized by Apple. Updates are delivered by
Sparkle, which installs an update only if its EdDSA signature matches the public
key built into the app and its code signature matches the installed app's team.
The speech model is verified file by file against pinned SHA-256 digests.
