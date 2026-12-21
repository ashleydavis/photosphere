# Check tree metadata

Writes a CSV comparing each file's filesystem metadata with the files merkle tree leaf metadata. It is read-only and uses only `psi debug merkle-tree --leaf-details` to read the whole tree in one run.

## Usage

```bash
bash scripts/check-tree-metadata.sh <database-directory> [output-csv-file]
```

- `<database-directory>`: the local database directory to inspect.
- `[output-csv-file]`: optional CSV file path. When omitted, the CSV is written to standard output.

The CSV columns are `path`, `file_size`, `file_modified`, `tree_size`, `tree_modified`, `size_matches`, `date_matches`, `in_merkle_tree` and `tree_hash`. Times are UTC in ISO 8601 format with milliseconds.
