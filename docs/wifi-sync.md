# Wi-Fi library sync

Bring a reader's books up to date over Wi-Fi: the reader fetches a list of the
books from a web server, downloads the new and changed ones onto the card, and
removes the ones that are gone. One server, any number of readers.

## What the user sees

- **On the card**, a file `/sync.txt`, plain `key = value` lines:

  ```
  ssid     = HomeNet
  password = correct horse
  url      = https://example.org/library/
  ```

  No file, no Sync entry. Nothing about the network is built into the firmware.
- **In Settings**, a "Sync library" entry. It shows one progress screen:
  connecting, the address it got, "12 new, 3 changed, 1 removed", then each
  book as it downloads, and a result line. Wi-Fi is off again afterwards.
- A failed sync leaves every book that was already there readable: a book is
  replaced only after its new copy is complete and checked.

## The server

Any static HTTPS (or HTTP) host. At `url` it serves:

- `manifest.txt`, one line per file below the card's `Books/`:

  ```
  sxos-manifest 1
  <sha256 hex> <size in bytes> <path relative to Books/>
  ...
  ```

  Paths use `/`, are UTF-8, and never contain `..` or start with `/`.
- each file at `url` + `Books/` + its path, with the path's components percent-encoded.

`library/make_card.py --publish DIR` (in sxos-adacore) writes exactly this:
the books and the manifest, ready to copy to a static host.

## How the reader does it

1. **Plan, offline.** Parse `manifest.txt` (`Sync_Manifest`, SPARK, rejects
   anything malformed: an untrusted file). Walk `Books/` on the card. A file
   is *kept* when the manifest has the same path and size and the card copy's
   SHA-256 matches; *new* or *changed* files are fetched; card files the
   manifest does not list are *removed*. Hashing every book on every sync
   costs a few seconds per 30 MB; a later version can keep the hashes in
   flash.
2. **Fetch.** For each new or changed file: download into a sibling
   `<name>.part` in the same directory, hashing as it streams; on a size or
   hash mismatch delete the part and report the book as failed. On success,
   delete the old copy (if any) and rename the part to the book's name (a
   rename within one directory). Leftover `.part` files are deleted at the
   start of each sync, and the library view ignores them.
3. **Remove** the files that are no longer listed, then empty directories.

## The pieces

| Unit | Where | What |
|---|---|---|
| `Sync_Config` | core, SPARK | parse `/sync.txt` |
| `Sync_Manifest` | core, SPARK | parse `manifest.txt` |
| `Sync_Plan` | core, SPARK | card listing + manifest → keep / fetch / remove |
| `SHA256` | core, SPARK | streaming SHA-256 (or the one in `ada_esp32s3`'s TLS library) |
| `Fat32` writes | core, SPARK | create, append, rename, delete, make directory (below) |
| `Card_IO.Write_Blocks` | device | SDMMC block writes |
| `Net_Fetch` | device | HTTP/1.1 GET with one redirect, over `ESP32S3.WiFi` + its TLS |
| `Sync_View` | core | the progress screen |

### FAT32 writes

sxos's FAT32 is read-only today. Sync needs a small write subset, every step
host-tested against disk images and checked with `fsck.fat -n`:

- allocate clusters (first fit from a free-cluster hint), chain them in
  **both** FATs, and mark FSInfo's free count unknown (`0xFFFFFFFF`, which
  every FAT driver accepts);
- create a directory entry with its long-name entries in a free run of a
  directory's slots, growing the directory by a cluster when there is none;
- write a file's data cluster by cluster, then its size in the entry;
- rename within a directory (rewrite the entries) and delete (mark the entries
  `0xE5`, free the chain).

Order of writes, so a power cut mid-sync never corrupts a book that was
already there: data, then FAT chain, then directory entry. At worst a cut
leaves a lost chain or a stray `.part` file, which the next sync deletes.

### Wi-Fi in the firmware

sxos already builds on the embedded (Jorvik) profile that `ada_esp32s3`'s
Wi-Fi driver needs. The build adds `esp32s3_wifi.gpr`, the Espressif Wi-Fi
and PHY blobs (`EXTRA_OBJS`) and `wifi_rom.ld` (`EXTRA_LD`), as its
`examples/esp32s3_wifi_http` does. The radio is started only for a sync and
stopped after it (`ESP32S3.WiFi` honours `phy_disable`).

## Testing

- Host (preview): `sync_check` builds a card image, a manifest and a local
  file server stand-in, runs plan + fetch + apply through the same core code,
  and runs `fsck.fat -n` on the image after each step, including after a
  simulated cut at every write.
- Device: one reader against a test server before the rest.

## Status

Design. Implementation order: FAT32 writes, manifest and plan, SHA-256, the
host sync check, then Wi-Fi and the screen.
