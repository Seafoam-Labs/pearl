# Kelpie beta release notes

Initial beta of the account-less community support chat for Devario OS. The
separate `kelpie` package provides `kelpied` (machine-wide daemon and
`org.devario.Kelpie1` system-bus service), `kelpie` (GTK4/libpearl client) and
`kelpictl` (D-Bus CLI). Chats are stored for 30 days from last activity;
registrations are open trust-on-first-use with a machine-scoped Ed25519 key.

## Accepted beta limitations

- **Closed-app notifications:** the client notifies only while its window is
  running (and not focused), and recovers missed replies when it next starts.
  Notifications while the app is closed are deferred; `kelpied` does not
  fan out pushes to the session bus.
- **Revocation open-socket window:** revocation rejects new HTTP/WSS requests
  immediately with `403 DEVICE_REVOKED`, but a WebSocket opened before
  revocation can keep receiving pushes until its next reconnect (up to the
  approximately two-hour connection lifetime).
- **Replay protection window:** requests are accepted inside the ±300-second
  timestamp window; `client_msg_id` and chat-create idempotency keys prevent
  duplicate effects. There is no dedicated nonce replay table.
- **Attachment expiry:** S3 attachment objects expire 30 days from upload, not
  from chat activity, so an active chat can reference an attachment that now
  returns `404`. The bucket is unversioned and presigned-upload size controls
  are deferred.
- **No backup or point-in-time recovery:** DynamoDB PITR and S3 versioning are
  disabled for beta. Table loss loses devices, chats and cached message rows.
- **TLS trust:** the API Gateway and attachment endpoints rely on the system
  CA store; certificate pinning is deferred.
