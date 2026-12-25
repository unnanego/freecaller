/// <reference path="../pb_data/types.d.ts" />

// Dead push tokens, reported by pushd (deploy/pocketbase/push/pushd.py).
//
//   POST /api/freecaller/internal/prune-devices
//        header X-Push-Secret: <contents of /etc/freecaller/pushd.secret>
//        {"devices": [{"id": "<devices record id>", "token": "<the dead token>"}]}
//   ->   {"pruned": n}
//
// pushd sends after the request that created the call has already replied, so
// it cannot prune inline the way the hook did; this is how the result comes
// back. It is reachable through Caddy like every other route, so it takes the
// shared secret and nothing else — no user auth, no superuser.
//
// A row is deleted only while it still holds the token that was reported dead.
// The send takes seconds, and a phone that re-registered inside that window has
// written a FRESH token into the same row: deleting it by id alone would take a
// live phone off the roster until its next launch.
routerAdd("POST", "/api/freecaller/internal/prune-devices", (e) => {
  let secret = ""
  try {
    secret = toString($os.readFile("/etc/freecaller/pushd.secret")).trim()
  } catch (err) {
    return e.json(503, { message: "pushd is not configured" })
  }
  const given = String(e.request.header.get("X-Push-Secret") || "")
  if (secret.length < 32 || given !== secret) {
    return e.json(403, { message: "Forbidden" })
  }

  let devices = []
  try {
    devices = e.requestInfo().body.devices || []
  } catch (err) {
    return e.json(400, { message: "Malformed request body" })
  }

  let pruned = 0
  for (let i = 0; i < devices.length && i < 50; i++) {
    const id = String(devices[i].id || "")
    const token = String(devices[i].token || "")
    if (!id || !token) continue
    try {
      const row = $app.findRecordById("devices", id)
      if (row.getString("voipToken") !== token && row.getString("fcmToken") !== token) {
        console.log("not pruning " + id + ": it has a new token since the send")
        continue
      }
      $app.delete(row)
      pruned++
      console.log("pruned dead device " + id)
    } catch (err) {
      // Already gone, or not ours to find: nothing to do either way.
    }
  }
  return e.json(200, { pruned: pruned })
})
