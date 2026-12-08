# Third-party software

The direct SMB client uses [SwiftSMB 5.3.0](https://github.com/RuiNelson/SwiftSMB/tree/v5.3.0) under the Apache License 2.0 and [PathWorks 2.1.0](https://github.com/RuiNelson/PathWorks/tree/v2.1.0) under the MIT license. The dependency revisions are recorded in `Packages/MountainCore/Package.resolved`.

SwiftSMB includes [libsmb2 at revision 61c0ba211cdc8e13056e1b1d9f4fa28b180f1984](https://github.com/RuiNelson/libsmb2-SwiftSMB/tree/61c0ba211cdc8e13056e1b1d9f4fa28b180f1984), under the GNU LGPL version 2.1 or later. That revision includes BearSSL components under the MIT license. Copies of the applicable licenses are in this directory.

The entire application source is available in this repository. To build and relink it with a modified library, clone the app and the SwiftSMB source with its submodules, point MountainCore's SwiftSMB dependency in `Package.swift` to that local checkout, and run the build commands in the app's README. File Provider registration uses an Apple signing team and the matching App Group and Keychain entitlements.
