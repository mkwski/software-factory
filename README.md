# Software Factory (`mkwski/software-factory`)

A central, reusable GitHub Actions Software Factory that runs autonomous coding harnesses (**OpenCode** or **Hermes Agent**) on GitHub-hosted cloud runners (`ubuntu-latest`) using **OpenRouter `:free` models** (with automatic fallback to **OpenCode Zen** free models).

Keep this repository separate from your product codebases: any product repository can invoke this factory via a single caller workflow.

---

## Repository Layout

```text
.
├── .github/workflows/factory-worker.yml   # Reusable workflow called by product repos
├── config/opencode.ci.json                # Non-interactive CI permissions for OpenCode
├── prompts/system-instructions.md         # Shared factory guardrails & system prompt
├── scripts/run-factory.sh                 # Free-model resolver, harness runner & verify loop
└── templates/product-factory.yml          # Copy-paste workflow for product repositories
```

---

## One-Time Setup

### 1. Publish `mkwski/software-factory`
- Keep `mkwski/software-factory` **Public** on GitHub so both your public and private product repositories can call `.github/workflows/factory-worker.yml@main` on GitHub Free.
- Store **no secrets** in this repository.

### 2. Configure OpenRouter Free Tier
1. Create an API key at <https://openrouter.ai/settings/keys>.
2. Go to <https://openrouter.ai/settings/privacy> and **enable prompt logging/training for free endpoints** (required by OpenRouter `:free` providers to avoid `404` responses in headless CI).

---

## Connecting Any Product Repository

In your target product repository (e.g., `mkwski/my-product`):

1. **Allow Actions to open Pull Requests:**
   Go to **Settings → Actions → General → Workflow permissions**, select **Read and write permissions**, and check **Allow GitHub Actions to create and approve pull requests**.
2. **Add your OpenRouter API key secret:**
   ```bash
   gh secret set OPENROUTER_API_KEY -R mkwski/my-product
   ```
3. **Copy the caller workflow:**
   Copy [`templates/product-factory.yml`](templates/product-factory.yml) into `my-product` at `.github/workflows/factory.yml` (optionally set `verify_cmd`, e.g. `"npm test"` or `"pytest"`).

---

## Triggering the Factory in a Product Repo

Once `.github/workflows/factory.yml` is on the default branch of `my-product`, you can trigger builds three ways:

1. **Issue Label:** Add the `factory` label to any GitHub Issue.
2. **Issue Comment:** Comment `/factory` (or `/factory <extra notes>`) on an Issue as the repo owner/collaborator.
3. **Manual Dispatch:** Go to **Actions → Software Factory → Run workflow**, and pass an `issue_number` or custom `task_prompt`, plus choose between `opencode` and `hermes`.

## How Free-Model Failover Works

`scripts/run-factory.sh` queries OpenRouter's live `/api/v1/models` catalog at runtime to select active `$0` (`:free`) models with native tool-calling support and `>=64k` context, automatically failing over across candidates (and **OpenCode Zen** free models when `harness: opencode`) if an upstream provider returns `429 Too Many Requests`.
