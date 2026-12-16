These fixtures test that the SDK can load objects saved with `Marshal.dump`
by langfuse-rb 0.12.4. The fixtures contain no client connections.

| Fixture | Contents |
| --- | --- |
| `populated_0_12_4.marshal` | Dataset with one embedded item after calling `items` |
| `unpopulated_0_12_4.marshal` | Same dataset before calling `items` |
| `empty_0_12_4.marshal` | Dataset without items |
| `item_0_12_4.marshal` | Single dataset item |

Keep the original 0.12.4 dumps when upgrading the SDK.
