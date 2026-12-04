# Vendored tauri-plugin-opener

This is the upstream `tauri-plugin-opener 2.5.4` source from
`tauri-apps/plugins-workspace` commit
`dc7f87bc7e9ea2514d06cb9fb13da740afee14a6`.

The local changes are limited to the Linux/BSD reveal backend and its command
wrapper: the D-Bus implementation uses the asynchronous `zbus 6` proxy API
instead of the removed `zbus::blocking` API. The rest of the plugin retains
the upstream 2.5.4 implementation and platform integrations.

The source is licensed under Apache-2.0 OR MIT; see the accompanying license
files.
