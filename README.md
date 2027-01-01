# XauXat

XauXat is an independent, work-in-progress mobile client for the SimpleX
network, maintained by Exsoria. It is a public native fork of SimpleX Chat and
is not affiliated with or endorsed by SimpleX Chat.

## iOS 0.0.1

This iOS candidate integrates the [SimpleX Chat 7.1.10 core](docs/xauxat/CORE_7110.md)
with an embedded Tor transport for messaging. Calls use a
separate relay path. Website previews are optional and can expose a device IP.
Users must accept the named preset operators' terms before connecting.

Internal testing uses TestFlight. The subscription requires verified StoreKit
access. Public distribution is pending operator, licensing, privacy, commercial
and device verification.

## Release documentation

- [Embedded Tor foundation](docs/xauxat/TOR_FOUNDATION.md)
- [TestFlight delivery requirements](docs/xauxat/TESTFLIGHT.md)
- [Plus and StoreKit tests](docs/xauxat/PLUS_STOREKIT.md)
- [Network terms](PRIVACY.md)
- [XauXat privacy notice](docs/xauxat/legal/Privacy-en.txt) and [terms](docs/xauxat/legal/Terms-en.txt)
- [Third-party notices](docs/xauxat/legal/ThirdParty.txt)
- [Release tests](docs/xauxat/RELEASE_QA.md)
- [SimpleX protocol and platform documentation](docs/SIMPLEX.md)

## Upstream

XauXat tracks the public
[`simplex-chat/simplex-chat`](https://github.com/simplex-chat/simplex-chat)
repository. Preserve the `upstream` remote locally when updating the fork:

```sh
git remote add upstream https://github.com/simplex-chat/simplex-chat.git
git fetch upstream
```

Protocol compatibility, public-infrastructure conditions and upstream changes
must be reviewed before each XauXat release.

## Licence and attribution

The code in this repository is distributed under GNU AGPLv3. See
[LICENSE](LICENSE). Original copyright notices are retained in the source and
history.

SimpleX and SimpleX Chat are trademarks of their respective owner. XauXat does
not use the SimpleX name or graphics as its own brand. Upstream graphic assets
remain subject to their separate
[asset licence](assets/ASSETS_LICENSE.md) and must not ship in a modified
XauXat distribution.
