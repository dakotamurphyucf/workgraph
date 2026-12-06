# Common envelopes and types

Generated from executable codecs.

Every success returns `{data, meta}` inside the JSON-RPC result. `data` is method-specific; `meta` preserves workspace/query revisions, durability, immutable captures and bounded-output diagnostics when applicable.

Counters and revisions are canonical nonnegative decimal strings; IDs use their declared codec grammar. `at_revision` guards consistency of current state; it does not request historical state. Entity revisions, immutable resource versions and workspace revisions are different guards.

Each method schema uses local `$defs` references, with no network or other file required for resolution. Extension bounds and mapped invariants remain authoritative in runtime validation.

```json
{
  "allOf": [
    {
      "$ref": "#/$defs/metadata_44ca83d3d2522d33cdb30c33866077f2c6bff517c6a08f16bb24f6b1c6deb5bd"
    }
  ],
  "description": "Only applicable metadata is present; null does not mean absent. Query revisions require query_scope. Planning and history feed positions are distinct.",
  "$defs": {
    "against_52e8f693f122d93c03f4c7a092eec2f1e038cccc187aa355da56050911ef7fbb": {
      "allOf": [
        {
          "$ref": "#/$defs/against_f5b4b0941ff8ab2b3f6c83d8f909be1fe02057945dd1c007a079eedc56ada7f6"
        }
      ],
      "description": "Exact positive policy source version."
    },
    "against_f5b4b0941ff8ab2b3f6c83d8f909be1fe02057945dd1c007a079eedc56ada7f6": {
      "additionalProperties": false,
      "properties": {
        "revision": {
          "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
          "type": "string",
          "x-maximumDecimal": "4611686018427387903"
        },
        "scope": {
          "$ref": "#/$defs/scope_142a5418c5291926be3bc554b9818414d4a900bb5cb50dbe1264ba6f928d9081"
        }
      },
      "required": [
        "scope",
        "revision"
      ],
      "type": "object"
    },
    "applied_override_4fb3138e05f1de4eeea3316e946eb069f899573d7aa3fa50994b9ab9bc35cb88": {
      "anyOf": [
        {
          "$ref": "#/$defs/applied_override_82fb40960bda2585b9e52ac8d592e8c8ae8859000ab1e4ad168539e12abdc173"
        },
        {
          "type": "null"
        }
      ]
    },
    "applied_override_82fb40960bda2585b9e52ac8d592e8c8ae8859000ab1e4ad168539e12abdc173": {
      "allOf": [
        {
          "$ref": "#/$defs/applied_override_a4cc21568c95c9b69bf2ba4290560ff5e9f4753db657ba8594874d5e9e4645e2"
        }
      ],
      "description": "Explicit project waivers bind an exact source and ticket membership revision."
    },
    "applied_override_a4cc21568c95c9b69bf2ba4290560ff5e9f4753db657ba8594874d5e9e4645e2": {
      "additionalProperties": false,
      "properties": {
        "against": {
          "$ref": "#/$defs/against_52e8f693f122d93c03f4c7a092eec2f1e038cccc187aa355da56050911ef7fbb"
        },
        "criteria": {
          "items": {
            "allOf": [
              {
                "type": "string",
                "x-maxUtf8Bytes": 96
              }
            ],
            "description": "Validated ASCII identifier."
          },
          "maxItems": 100,
          "type": "array"
        },
        "membership_revision": {
          "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
          "type": "string",
          "x-maximumDecimal": "4611686018427387903"
        },
        "reason": {
          "type": "string",
          "x-maxUtf8Bytes": 4096
        },
        "reviewers": {
          "$ref": "#/$defs/reviewers_6b7f03e21694e496735138a7f340f74bc0dbaa160ea31ff8098b22ba002cb15e"
        },
        "validators": {
          "items": {
            "type": "string",
            "x-maxUtf8Bytes": 96
          },
          "maxItems": 100,
          "type": "array"
        },
        "waive_separate_actor": {
          "type": "boolean"
        }
      },
      "required": [
        "against",
        "membership_revision",
        "reviewers",
        "validators",
        "criteria",
        "waive_separate_actor",
        "reason"
      ],
      "type": "object"
    },
    "criterion_40a980688e5dbfc582d7b6969303484925b978458f192fc76eea1b58291dde2f": {
      "allOf": [
        {
          "$ref": "#/$defs/criterion_7df1406ff08bc27e0ceca467f982273de47c524cf9109c574cf94cabdef3aea4"
        }
      ],
      "description": "Criterion identity includes the scope and exact policy version."
    },
    "criterion_7df1406ff08bc27e0ceca467f982273de47c524cf9109c574cf94cabdef3aea4": {
      "additionalProperties": false,
      "properties": {
        "key": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        },
        "policy_revision": {
          "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
          "type": "string",
          "x-maximumDecimal": "4611686018427387903"
        },
        "scope": {
          "$ref": "#/$defs/scope_142a5418c5291926be3bc554b9818414d4a900bb5cb50dbe1264ba6f928d9081"
        }
      },
      "required": [
        "scope",
        "policy_revision",
        "key"
      ],
      "type": "object"
    },
    "evidence_pins_0aec0c0ad7cf8cb6ae809ced07e01ab31275c6ddedfbe00f257f0827d78cdda9": {
      "oneOf": [
        {
          "$ref": "#/$defs/evidence_pins_c9d81e6ed737bea66681128f75178ff3a96a3ad5ec9319ea612b9c176a844c58"
        },
        {
          "$ref": "#/$defs/evidence_pins_2c82864f96c5e2d824fa6b7ed3218a38c1cc1780703a872d8a70a39ec9f593a3"
        },
        {
          "additionalProperties": false,
          "properties": {
            "kind": {
              "const": "commit",
              "type": "string"
            },
            "object_id": {
              "type": "string",
              "x-maxUtf8Bytes": 64
            },
            "repository": {
              "type": "string",
              "x-maxUtf8Bytes": 1024
            }
          },
          "required": [
            "kind",
            "repository",
            "object_id"
          ],
          "type": "object"
        },
        {
          "additionalProperties": false,
          "properties": {
            "digest": {
              "type": "string",
              "x-maxUtf8Bytes": 64
            },
            "kind": {
              "const": "checksum",
              "type": "string"
            },
            "source": {
              "type": "string",
              "x-maxUtf8Bytes": 1024
            }
          },
          "required": [
            "kind",
            "source",
            "digest"
          ],
          "type": "object"
        },
        {
          "$ref": "#/$defs/evidence_pins_5267007db0f8c7daa6e3bf92117894dd9ccc3615990094772f184390f184e559"
        },
        {
          "$ref": "#/$defs/evidence_pins_5da1eff5bc84634ea8b2223aeeacafa62fb5d06befa47a6c9f624ff379059a7d"
        },
        {
          "$ref": "#/$defs/evidence_pins_b4444c5a675b3a72bdbbe98a7b264235b4eb89efc01a7b9ceb60dcd97e0f5115"
        },
        {
          "$ref": "#/$defs/evidence_pins_4bdd92183296fa261cae0343fa16772e715e30f85affe42c00207102d84fd508"
        }
      ]
    },
    "evidence_pins_2c82864f96c5e2d824fa6b7ed3218a38c1cc1780703a872d8a70a39ec9f593a3": {
      "additionalProperties": false,
      "properties": {
        "kind": {
          "const": "event",
          "type": "string"
        },
        "sequence": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Positive exact version."
        },
        "session_id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        }
      },
      "required": [
        "kind",
        "session_id",
        "sequence"
      ],
      "type": "object"
    },
    "evidence_pins_4bdd92183296fa261cae0343fa16772e715e30f85affe42c00207102d84fd508": {
      "additionalProperties": false,
      "properties": {
        "decision_id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        },
        "kind": {
          "const": "decision",
          "type": "string"
        },
        "revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Positive exact version."
        }
      },
      "required": [
        "kind",
        "decision_id",
        "revision"
      ],
      "type": "object"
    },
    "evidence_pins_5267007db0f8c7daa6e3bf92117894dd9ccc3615990094772f184390f184e559": {
      "additionalProperties": false,
      "properties": {
        "comment_id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        },
        "kind": {
          "const": "comment",
          "type": "string"
        },
        "revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Positive exact version."
        }
      },
      "required": [
        "kind",
        "comment_id",
        "revision"
      ],
      "type": "object"
    },
    "evidence_pins_5da1eff5bc84634ea8b2223aeeacafa62fb5d06befa47a6c9f624ff379059a7d": {
      "additionalProperties": false,
      "properties": {
        "amendment_id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        },
        "kind": {
          "const": "amendment",
          "type": "string"
        },
        "revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Positive exact version."
        }
      },
      "required": [
        "kind",
        "amendment_id",
        "revision"
      ],
      "type": "object"
    },
    "evidence_pins_6870c269f0f4ae9884d0e92db20d97abe68bbde75ac80bc0da0fc044665be5a0": {
      "allOf": [
        {
          "$ref": "#/$defs/evidence_pins_0aec0c0ad7cf8cb6ae809ced07e01ab31275c6ddedfbe00f257f0827d78cdda9"
        }
      ],
      "description": "Immutable exact historical provenance pin."
    },
    "evidence_pins_b4444c5a675b3a72bdbbe98a7b264235b4eb89efc01a7b9ceb60dcd97e0f5115": {
      "additionalProperties": false,
      "properties": {
        "contract_id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        },
        "kind": {
          "const": "contract",
          "type": "string"
        },
        "revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Positive exact version."
        }
      },
      "required": [
        "kind",
        "contract_id",
        "revision"
      ],
      "type": "object"
    },
    "evidence_pins_c9d81e6ed737bea66681128f75178ff3a96a3ad5ec9319ea612b9c176a844c58": {
      "additionalProperties": false,
      "properties": {
        "digest": {
          "type": "string",
          "x-maxUtf8Bytes": 64
        },
        "kind": {
          "const": "resource",
          "type": "string"
        },
        "resource_id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          ],
          "description": "Validated ASCII identifier."
        },
        "revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Positive exact version."
        }
      },
      "required": [
        "kind",
        "resource_id",
        "revision",
        "digest"
      ],
      "type": "object"
    },
    "metadata_44ca83d3d2522d33cdb30c33866077f2c6bff517c6a08f16bb24f6b1c6deb5bd": {
      "additionalProperties": false,
      "properties": {
        "budget": {
          "allOf": [
            {
              "additionalProperties": false,
              "properties": {
                "details": {
                  "items": {
                    "allOf": [
                      {
                        "additionalProperties": false,
                        "properties": {
                          "kind": {
                            "enum": [
                              "text_bytes",
                              "items"
                            ],
                            "type": "string"
                          },
                          "omitted": {
                            "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                            "type": "string",
                            "x-maximumDecimal": "4611686018427387903"
                          },
                          "path": {
                            "type": "string",
                            "x-maxUtf8Bytes": 4194304
                          }
                        },
                        "required": [
                          "path",
                          "kind",
                          "omitted"
                        ],
                        "type": "object"
                      }
                    ],
                    "description": "Path is a JSON pointer into the public result; omitted is positive."
                  },
                  "maxItems": 4,
                  "type": "array"
                },
                "details_complete": {
                  "type": "boolean"
                },
                "max_bytes": {
                  "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                  "type": "string",
                  "x-maximumDecimal": "4611686018427387903"
                },
                "omitted_fields": {
                  "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                  "type": "string",
                  "x-maximumDecimal": "4611686018427387903"
                },
                "omitted_items": {
                  "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                  "type": "string",
                  "x-maximumDecimal": "4611686018427387903"
                },
                "returned_bytes": {
                  "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                  "type": "string",
                  "x-maximumDecimal": "4611686018427387903"
                },
                "truncated": {
                  "type": "boolean"
                }
              },
              "required": [
                "max_bytes",
                "returned_bytes",
                "truncated",
                "omitted_fields",
                "omitted_items",
                "details",
                "details_complete"
              ],
              "type": "object"
            }
          ],
          "description": "4096 <= returned-byte budget <= 1048576; returned_bytes <= max_bytes. Truncated iff fields or items were omitted. Detail paths are unique; item counts and text-field counts cannot exceed totals, and equal them when details_complete is true."
        },
        "durable": {
          "type": "boolean"
        },
        "history_capture": {
          "allOf": [
            {
              "additionalProperties": false,
              "properties": {
                "head": {
                  "anyOf": [
                    {
                      "allOf": [
                        {
                          "type": "string",
                          "x-maxUtf8Bytes": 64
                        }
                      ],
                      "description": "64 lowercase hexadecimal SHA-256 characters."
                    },
                    {
                      "type": "null"
                    }
                  ]
                },
                "sequence": {
                  "allOf": [
                    {
                      "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                      "type": "string",
                      "x-maximumDecimal": "10000000"
                    }
                  ],
                  "description": "History journal commit sequence, independent of planning."
                },
                "sessions": {
                  "items": {
                    "additionalProperties": false,
                    "properties": {
                      "session_id": {
                        "allOf": [
                          {
                            "type": "string",
                            "x-maxUtf8Bytes": 96
                          }
                        ],
                        "description": "Session identifier."
                      },
                      "through": {
                        "allOf": [
                          {
                            "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                            "type": "string",
                            "x-maximumDecimal": "10000000"
                          }
                        ],
                        "description": "Event sequence within one history session."
                      }
                    },
                    "required": [
                      "session_id",
                      "through"
                    ],
                    "type": "object"
                  },
                  "maxItems": 10000000,
                  "type": "array"
                },
                "workspace_id": {
                  "allOf": [
                    {
                      "type": "string",
                      "x-maxUtf8Bytes": 96
                    }
                  ],
                  "description": "Workspace identifier."
                }
              },
              "required": [
                "workspace_id",
                "head",
                "sequence"
              ],
              "type": "object"
            }
          ],
          "description": "Immutable history journal capture. Zero sequence iff head is null; an empty capture has no sessions. Omitted sessions means watermarks are not included, not that the workspace has no sessions. Session IDs are unique; through counts session events, not journal commits."
        },
        "history_sequence": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "10000000"
            }
          ],
          "description": "History journal commit sequence, independent of planning."
        },
        "pagination": {
          "allOf": [
            {
              "allOf": [
                {
                  "allOf": [
                    {
                      "properties": {
                        "capture": {
                          "x-maxCanonicalBytes": 4096,
                          "x-maxDepth": 4
                        },
                        "complete": {
                          "type": "boolean"
                        },
                        "consistency": {
                          "enum": [
                            "snapshot_guard",
                            "current_revision_guard",
                            "opaque_captured_cursor",
                            "current_revision_cursor",
                            "notification_through",
                            "immutable_history_head",
                            "run_revision_and_history_head"
                          ],
                          "type": "string"
                        },
                        "max_bytes": {
                          "allOf": [
                            {
                              "const": "65536",
                              "type": "string"
                            }
                          ],
                          "description": "Fixed cap on this continuation metadata object only. Independent of the request max_bytes and the daemon page budget in meta.budget.max_bytes."
                        },
                        "next_request": {
                          "$ref": "#/$defs/next_request_001f8c3a3c0ec01762b6a78983f1a5d31310b42f6421426d6a09744548c2e178"
                        },
                        "required_bytes": {
                          "anyOf": [
                            {
                              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                              "type": "string",
                              "x-maximumDecimal": "4611686018427387903"
                            },
                            {
                              "type": "null"
                            }
                          ]
                        },
                        "retry_request": {
                          "$ref": "#/$defs/next_request_001f8c3a3c0ec01762b6a78983f1a5d31310b42f6421426d6a09744548c2e178"
                        },
                        "returned_bytes": {
                          "allOf": [
                            {
                              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
                              "type": "string",
                              "x-maximumDecimal": "4611686018427387903"
                            }
                          ],
                          "description": "Canonical UTF-8 bytes of this continuation metadata object only; not the returned page. Page bytes are reported in meta.budget.returned_bytes when available."
                        },
                        "stop": {
                          "enum": [
                            "complete",
                            "page_limit",
                            "byte_limit",
                            "no_progress",
                            "needs_larger_budget",
                            "indexing_incomplete",
                            "server_field_omissions",
                            "server_item_omissions",
                            "error",
                            "metadata_limit"
                          ],
                          "type": "string"
                        }
                      },
                      "required": [
                        "complete",
                        "stop",
                        "consistency",
                        "capture",
                        "next_request",
                        "retry_request",
                        "required_bytes",
                        "returned_bytes",
                        "max_bytes"
                      ],
                      "type": "object"
                    },
                    {
                      "properties": {
                        "sections": {
                          "items": {
                            "allOf": [
                              {
                                "additionalProperties": false,
                                "properties": {
                                  "complete": {
                                    "type": "boolean"
                                  },
                                  "next_request": {
                                    "$ref": "#/$defs/next_request_001f8c3a3c0ec01762b6a78983f1a5d31310b42f6421426d6a09744548c2e178"
                                  },
                                  "path": {
                                    "type": "string",
                                    "x-maxUtf8Bytes": 256
                                  },
                                  "response_path": {
                                    "type": "string",
                                    "x-maxUtf8Bytes": 256
                                  },
                                  "retry_request": {
                                    "$ref": "#/$defs/next_request_001f8c3a3c0ec01762b6a78983f1a5d31310b42f6421426d6a09744548c2e178"
                                  },
                                  "stop": {
                                    "enum": [
                                      "complete",
                                      "page_limit",
                                      "byte_limit",
                                      "no_progress",
                                      "needs_larger_budget",
                                      "indexing_incomplete",
                                      "server_field_omissions",
                                      "server_item_omissions",
                                      "error",
                                      "metadata_limit"
                                    ],
                                    "type": "string"
                                  }
                                },
                                "required": [
                                  "path",
                                  "complete",
                                  "stop",
                                  "next_request",
                                  "retry_request"
                                ],
                                "type": "object"
                              }
                            ],
                            "description": "Validated bounded client-added continuation metadata; daemon payload budget remains separate."
                          },
                          "maxItems": 32,
                          "type": "array"
                        }
                      },
                      "required": [],
                      "type": "object"
                    }
                  ],
                  "unevaluatedProperties": false
                }
              ],
              "description": "Flat continuation or independently paged nested sections. Section paths identify the portion to consume from each subsequent response."
            }
          ],
          "description": "Validated bounded client-added continuation metadata; daemon payload budget remains separate."
        },
        "query_revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Pagination capture revision within the accompanying query_scope."
        },
        "query_scope": {
          "enum": [
            "communication",
            "runs",
            "evidence",
            "policy"
          ],
          "type": "string"
        },
        "snapshot": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 64
            }
          ],
          "description": "64 lowercase hexadecimal SHA-256 characters."
        },
        "workspace_revision": {
          "allOf": [
            {
              "pattern": "^(0|[1-9][0-9]*)(?![\\s\\S])",
              "type": "string",
              "x-maximumDecimal": "4611686018427387903"
            }
          ],
          "description": "Workspace planning transaction revision."
        }
      },
      "required": [],
      "type": "object"
    },
    "metadata_93c5f574e0aac3d481fedfcd8c2f159e0601270f67d6aebf91aa0decfa01719e": {
      "allOf": [
        {
          "$ref": "#/$defs/metadata_44ca83d3d2522d33cdb30c33866077f2c6bff517c6a08f16bb24f6b1c6deb5bd"
        }
      ],
      "description": "Only applicable metadata is present; null does not mean absent. Query revisions require query_scope. Planning and history feed positions are distinct."
    },
    "next_request_001f8c3a3c0ec01762b6a78983f1a5d31310b42f6421426d6a09744548c2e178": {
      "anyOf": [
        {
          "$ref": "#/$defs/next_request_cc925313c77557ce2c69193732fdc91b1a4f226bc807a09531ab11a29cb43ae5"
        },
        {
          "type": "null"
        }
      ]
    },
    "next_request_cc925313c77557ce2c69193732fdc91b1a4f226bc807a09531ab11a29cb43ae5": {
      "additionalProperties": false,
      "properties": {
        "id": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 256
            }
          ],
          "description": "Nonempty exact request field."
        },
        "jsonrpc": {
          "const": "2.0",
          "type": "string"
        },
        "method": {
          "allOf": [
            {
              "type": "string",
              "x-maxUtf8Bytes": 128
            }
          ],
          "description": "Nonempty exact request field."
        },
        "params": {
          "allOf": [
            {
              "x-maxCanonicalBytes": 4194304,
              "x-maxDepth": 64
            }
          ],
          "description": "Validated bounded client-added continuation metadata; daemon payload budget remains separate."
        },
        "workgraph_api": {
          "const": "0.7",
          "type": "string"
        }
      },
      "required": [
        "jsonrpc",
        "workgraph_api",
        "id",
        "method",
        "params"
      ],
      "type": "object"
    },
    "reviewers_6b7f03e21694e496735138a7f340f74bc0dbaa160ea31ff8098b22ba002cb15e": {
      "items": {
        "$ref": "#/$defs/reviewers_f8c04dc02227b77284d9cd00c0ca1309f9def3c7176e6631e898c58a6855f1c5"
      },
      "maxItems": 100,
      "type": "array"
    },
    "reviewers_7e6c13c69521c1d79c68eacae68fe64365398954f5129a22580022ce9335b790": {
      "oneOf": [
        {
          "additionalProperties": false,
          "properties": {
            "actor_id": {
              "allOf": [
                {
                  "type": "string",
                  "x-maxUtf8Bytes": 96
                }
              ],
              "description": "Validated ASCII identifier."
            },
            "kind": {
              "const": "actor",
              "type": "string"
            }
          },
          "required": [
            "kind",
            "actor_id"
          ],
          "type": "object"
        },
        {
          "additionalProperties": false,
          "properties": {
            "kind": {
              "const": "role",
              "type": "string"
            },
            "member_ids": {
              "items": {
                "allOf": [
                  {
                    "type": "string",
                    "x-maxUtf8Bytes": 96
                  }
                ],
                "description": "Validated ASCII identifier."
              },
              "maxItems": 100,
              "type": "array"
            },
            "name": {
              "type": "string",
              "x-maxUtf8Bytes": 96
            }
          },
          "required": [
            "kind",
            "name",
            "member_ids"
          ],
          "type": "object"
        }
      ]
    },
    "reviewers_f8c04dc02227b77284d9cd00c0ca1309f9def3c7176e6631e898c58a6855f1c5": {
      "allOf": [
        {
          "$ref": "#/$defs/reviewers_7e6c13c69521c1d79c68eacae68fe64365398954f5129a22580022ce9335b790"
        }
      ],
      "description": "Named reviewer or nonempty explicit reviewer role."
    },
    "scope_142a5418c5291926be3bc554b9818414d4a900bb5cb50dbe1264ba6f928d9081": {
      "oneOf": [
        {
          "additionalProperties": false,
          "properties": {
            "kind": {
              "const": "project",
              "type": "string"
            },
            "project_id": {
              "allOf": [
                {
                  "type": "string",
                  "x-maxUtf8Bytes": 96
                }
              ],
              "description": "Validated ASCII identifier."
            }
          },
          "required": [
            "kind",
            "project_id"
          ],
          "type": "object"
        },
        {
          "additionalProperties": false,
          "properties": {
            "kind": {
              "const": "ticket",
              "type": "string"
            },
            "ticket_id": {
              "allOf": [
                {
                  "type": "string",
                  "x-maxUtf8Bytes": 96
                }
              ],
              "description": "Validated ASCII identifier."
            }
          },
          "required": [
            "kind",
            "ticket_id"
          ],
          "type": "object"
        }
      ]
    }
  }
}
```
