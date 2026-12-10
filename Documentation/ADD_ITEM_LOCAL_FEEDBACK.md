# Manual Add Item confirmation

The quick Add, duplicate-confirmed Add Anyway, and final Add steps share one save path.
Only an accepted mutation with changed local inventory gets the confirmation. Taps during
that save cannot re-enter it. The confirmation says "on this device": it means the loaded
local inventory accepted the change through its normal persistence pipeline, not that a disk
write or remote receipt was independently acknowledged.

The checkmark plays one brief non-repeating effect. With Reduce Motion on, it stays still.
The success message is announced with Undo available; the icon is decorative. Undo uses
the exact existing inventory journal entry and keeps the normal Undo toast window. It
does not undo a more recent action. The existing conflict-aware undo preserves newer edits.

The separate “Household sync pending” line is only displayed while one of this mutation's
new inventory operations is still in the observable queue. If those exact operations are
cleared or replaced, the line disappears without a “synced” claim. Solo mode, rejected
mutations, and unrelated queued changes do not produce that line.

Follow-up device checks: test quick Add, Add Anyway, and final Add; tap rapidly and verify
one write and one effect; exercise Undo for a new row and a merged quantity; check that a
newer edit is preserved. Toggle Reduce Motion and VoiceOver, check accessibility-size
text and Undo reachability, and verify household pending shows offline and disappears when
the matching operation leaves the queue. Barcode/Browse are separate flows and unchanged.
