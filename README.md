# `copy-gitlab-labels`

A simple bash script to copy labels from one Gitlab project to another. It uses the Gitlab API to fetch labels from the source project and create them in the target project.

## Usage

1. Create a token with `api` scope in Gitlab.
2. Get the project IDs for both the source and target projects. ![Where to find the project id](image.png)
3. Make sure you have `curl` and `jq` installed on your system.
4. Run the script with the appropriate arguments:
   ```bash
   ./copy-gitlab-labels.sh [--promote] <source_api_base_url> <target_api_base_url> <source_project_id> <target_project_id> <private_token>
   ```

## Example

```bash
./copy-gitlab-labels.sh https://gitlab.com/api/v4 https://gitlab.com/api/v4 123 456 glpat-xxxxxxxx
```

```bash
./copy-gitlab-labels.sh --promote https://gitlab.com/api/v4 https://gitlab.com/api/v4 123 456 glpat-xxxxxxxx
```

## Behavior

- Copies label fields: `name`, `description`, `color`
- Handles pagination when fetching source labels
- Skips labels that already exist in the target project
- Optionally promotes each newly created target project label using `PUT /projects/:id/labels/:label_id/promote` with `--promote`
- Uses the `PRIVATE-TOKEN` header for authentication
- Returns non-zero exit code if one or more labels fail to copy

## Requirements

- `bash`
- `curl`
- `jq`

## Ressources

https://docs.gitlab.com/api/labels/
