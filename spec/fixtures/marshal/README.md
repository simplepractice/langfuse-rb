Marshal dumps written by the released langfuse-rb 0.12.4 gem.

- `populated_0_12_4.marshal`: `DatasetClient` with one embedded item, after `items` was called.
- `unpopulated_0_12_4.marshal`: the same dataset before `items` was called.
- `empty_0_12_4.marshal`: `DatasetClient` without items and without a client.
- `item_0_12_4.marshal`: `DatasetItemClient` without a client.

Each object was built without a client and written with `Marshal.dump`. The specs
load them to prove that objects cached by 0.12.4 still work after an upgrade.
Do not regenerate them with a later version.
