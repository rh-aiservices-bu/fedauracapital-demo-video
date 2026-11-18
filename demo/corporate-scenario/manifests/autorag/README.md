# AutoRAG for the Fed Aura demo

AutoRAG (Gen AI studio, Tech Preview on RHOAI 3.6) sweeps chunking, retrieval
and model combinations over a document set and scores them against an evaluation
dataset. The workshop GitOps (`autorag-user1`..`user4`) uploads the documents and
the dataset into each workspace's S3 bucket; everything else is a UI step.

Verified end to end on ocp.7wzjt.sandbox2233 on 2026-11-18: run
`FedAuraAutoRAG` in `wksp-user1` **Succeeded** in 30 minutes.

## Two things block a run out of the box

### 1. There is no embedding model in MaaS

MaaS registers chat models only, and `/maas-api/v1/models` returns no
`model_type` field at all. So the "Select models" dialog offers the *same* list
under both **Foundation models** and **Embedding models**. Pick a chat model as
the embedder and the run fails when it tries to index.

Fixed by `../model-embeddings-bge-m3.yaml`, which registers `bge-m3` as a real
embedding model. The key detail is `apiFormat: openai-embeddings`, which is
**not** in the CRD docs - see the comments in that file for how the ext-proc
error message gives the value away.

After applying it the dialog goes from 7 to 8 models and the embedder is
identifiable by its display name, **BGE-M3 Embeddings**. Note the lists are
still not filtered by type - `bge-m3` also appears under Foundation models, and
the chat models still appear under Embedding models. The separation is naming
convention only. Worth a RHOAIENG ticket if it should be enforced.

### 2. The shipped evaluation dataset has the wrong schema

The workshop's `autorag-test-data.json` predates a field rename. The run dies in
`documents-discovery`:

```
ai4rag.utils.data.test_data_loader.TestDataLoaderError: Incorrect or incomplete
keys in test data record at index 0. Each record must contain exactly:
['correct_answer_document_keys', 'correct_answers', 'question'].
```

Two separate problems:

- the key is `correct_answer_document_ids`, not `correct_answer_document_keys`.
  `_parse_and_validate` compares the record's key **set for equality**, so adding
  the new key alongside the old one still fails - it has to be a rename.
- the values are bare basenames (`fha.pdf`). `ai4rag` names an ingested S3
  document by its **object key**: `text_extraction.py` does
  `doc_name = doc_key or input_file.name` and preserves directory structure "so
  that files sharing a basename in different folders stay distinct downstream".
  The knowledge source here is the `docs/` folder, so the ground-truth keys must
  read `docs/fha.pdf`.

That second one is the dangerous one: with bare basenames the pipeline **runs to
completion** and scores 0 on every retrieval. A silent wrong answer is worse
than the crash.

`fix-autorag-test-data.sh` rewrites both and uploads the result. It is
idempotent, validates before and after against the loader's contract, and keeps
a one-time `.workshop-bak` of the pristine shipped file (it will not overwrite an
existing backup with already-corrected content).

```bash
./fix-autorag-test-data.sh                 # wksp-user1
NS=wksp-user2 ./fix-autorag-test-data.sh
```

Re-run it after an ArgoCD re-sync, which restores the shipped file.

## The run configuration (UI only)

Nothing below is expressible as a manifest; the workshop chart defines no models.

| Field | Value used |
|-------|-----------|
| MaaS connection | `fedaura-maas` |
| S3 connection | `autorag` |
| Knowledge source | the `docs/` folder (`fha.pdf`, `internal-policies.pdf`) |
| Vector database | `fedaura-vectordb` |
| Evaluation dataset | `autorag-test-data.json` from S3 |
| Optimization metric | Overall score |
| Run preset | Faster (4 vCPU, 16 GiB) |
| Max RAG patterns | 5 |
| **Foundation models** | Claude Opus 5.1, Gemini 3 Pro |
| **Embedding models** | BGE-M3 Embeddings |

Only the two cloud-backed models are selected as foundation models on purpose.
The three on-prem entries (gpt-oss 120B, Kimi K3, Nemotron) are llm-d simulator
pods, so their generations would make the evaluation scores meaningless.

## What the result looked like

```
Rank | Pattern   | Models                  | Overall score
   1 | Pattern 3 | claude-opus-5-1 bge-m3  | 0.962   <- winner
   2 | Pattern 2 | claude-opus-5-1 bge-m3  | 0.957
   3 | Pattern 1 | claude-opus-5-1 bge-m3  | 0.955
```

Two things to expect on camera:

- it evaluated **3** patterns, not the 5 configured. `models-pre-selector` narrows
  the search space first, so Max RAG patterns is an upper bound, not a target.
- only `claude-opus-5-1` reached the leaderboard; the pre-selector dropped
  `gemini-3-pro` before optimization. That is the component working as designed,
  not a failure.

Pipeline logs show the traffic is genuine, both through the MaaS gateway:

```
POST /v1/embeddings       -> 200 OK   (bge-m3)
POST /v1/chat/completions -> 200 OK   (claude-opus-5-1)
ai4rag - INFO - Evaluating RAG Pattern 'Pattern2' using ['unitxt', 'ragas']
```

## If the run dies in its first step

`publish-component-stage-map` failing with
`The node was low on resource: ephemeral-storage` is not an AutoRAG problem - it
is node disk pressure from the uncapped Prometheus TSDB. See
`../cluster-monitoring-retention.yaml`.
