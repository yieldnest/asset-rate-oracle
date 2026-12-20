# Bounded rate oracle design decisions

20 December 2026 · Design notes for the next implementation. The [README](../README.md) describes the current code.

## 1. Option B selected — snapshots only tighten the band

On a due in-band snapshot, intersect the accrued band with the margins around the observed rate.

```
lowerAnchor = max(accruedLower, source × (1 − lowerMargin))
upperAnchor = min(accruedUpper, source × (1 + upperMargin))
```

Store both anchors with one checkpoint time. Round the floor up and the ceiling down. The observation remains inside the new band, including when it equals either edge. A snapshot grants no additional headroom. Linear growth restarts from the saved bounds and compounds across checkpoints.

## 2. Breaches

While the source is outside the band, ordinary snapshots leave both references and their growth start times unchanged. Both bounds continue to accrue growth. Configure each side independently to return the breached bound (`Cap`), revert the read (`Revert`) or return the live rate (`Ignore`). These actions only affect price reads. Normal operation resumes automatically when the live rate is back inside the band.

## 3. Growth

Set the annual upper and lower growth rates independently. Growth is linear between snapshots. The lower rate is signed so the floor can rise, stay flat or fall. Growth rate changes preserve both accrued bounds and apply prospectively.

## 4. Guardian recovery

`GUARDIAN_ROLE` can call `acceptRate(minRate, maxRate)` during a persistent breach. Read the live source, require a nonzero rate within the inclusive approved range, then reset both bounds around that rate and restart growth. The guardian cannot supply an arbitrary reference.

## 5. Integration

Use one upgradeable proxy per asset. Keep the source and consumer interfaces generic. Expose `getPrice(address)`, `updateSnapshot()` and `isCapped()` for compatibility with ResilientOracle. Preserve the source's units and scale.

## 6. Controls

| Authority | Operations |
|---|---|
| Anyone | Call `updateSnapshot()` subject to the roll interval and breach rules |
| `CONFIG_ROLE` | Change growth rates, margins, roll interval and each side's action |
| `GUARDIAN_ROLE` | Accept a validated live rate |
| `DEFAULT_ADMIN_ROLE` | Grant and revoke roles |
| Timelocked governance | Replace the source after validating its initial live rate |
| Proxy admin | Upgrade the implementation |
