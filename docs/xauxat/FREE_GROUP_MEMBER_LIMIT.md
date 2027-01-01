# Private group admission on iOS

Free and Plus have the same limit of 100 occupied places. The app applies this limit to new admissions. Imports, an expired subscription and a change of plan leave existing members in place. Channels use their separate admission policy.

## Who counts

- Count the local user when current, plus current group members and direct invitations already sent. The core returns the local user separately in `groupInfo.membership`. See `getGroupMembers` in [Groups.hs](../../src/Simplex/Chat/Store/Groups.hs).
- Requests awaiting approval or review, removed, rejected, departed, deleted and unknown historical members do not count.
- Generating a contact link does not reserve a place. A group invitation consumes a place once sent. The app checks capacity again at redemption.

## Enforcement

The [iOS API](../../apps/ios/Shared/Model/SimpleXAPI.swift) uses one constant, `XAUXAT_GROUP_MEMBER_LIMIT`. Private group profile creation and updates request member review. The group-link screen also requests review for older private groups. Direct invitations, batches, link creation and sharing, and approval re-read membership. A failure to read membership prevents new admissions. A full or oversized imported group can admit new members once occupancy drops below 100.

This is a local check. Two administrators acting concurrently can observe the same remaining capacity. A different client can have a different policy. The app makes no global reservation and promises no relay capacity.

## Verification

Run `python3 scripts/ios/test-group-capacity.py` with Swift installed. The fixture exercises the production occupancy and admission logic around 20 and 100 places and simulates a failed lookup. On two devices, also test pending approval, a held invitation, an imported group over the limit, link creation and redemption, renewal and expiry. Validate fan-out, reconnects, and database growth under an authorised test load before making performance claims.
