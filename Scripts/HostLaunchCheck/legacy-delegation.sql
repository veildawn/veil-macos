-- A completed delegated thread from before 0.2.40, without delegation.dependencies.
INSERT INTO thread (id, grp, lifecycle, updated_at, data)
VALUES ('thr_01mcc5rqx0e00a19mfawq98n15', 'done', 'done', 1800000004, CAST('{
  "id": "thr_01mcc5rqx0e00a19mfawq98n15",
  "parentThreadID": "thr_01mcc5rnyge00arhqsm91gptch",
  "delegation": {
    "parent": "thr_01mcc5rnyge00arhqsm91gptch",
    "source": "trn_01mcc5rnyge00ty1am6nssg82h",
    "role": {
      "id": "code", "ceiling": "supervised", "concurrent": 1, "fallback": true,
      "instructions": "Test", "isolated": false, "readOnly": false,
      "selection": {"instance": "pin_01jf3q6z9ve2s8x4tqk5m7c0bd", "options": {}}
    },
    "maxSeconds": 1800, "maxTokens": 200000, "excludesCacheReads": true,
    "requestWait": {"seconds": 0}, "returned": true, "cancelled": false
  },
  "group": "done", "lifecycle": "done", "status": "idle", "pinned": false, "userRenamed": false,
  "createdAt": 821692804, "updatedAt": 821692804,
  "workMode": "direct", "runtimeMode": "supervised", "workspaceMode": "main",
  "workspace": {"ready": {"isGit": false, "path": "/tmp/example"}},
  "selection": {"instance": "pin_01jf3q6z9ve2s8x4tqk5m7c0bd", "options": {}},
  "nextItemOrdinal": 3, "nextTurnOrdinal": 2, "queuedTurnIDs": [],
  "pendingRequestCount": 0, "weakAttention": false,
  "changeStats": {"additions": 0, "deletions": 0, "files": 0}
}' AS BLOB));
