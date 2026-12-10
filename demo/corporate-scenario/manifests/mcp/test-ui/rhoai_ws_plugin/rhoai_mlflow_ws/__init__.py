"""Inject RHOAI's workspace header into every MLflow REST call.

RHOAI's MLflow is multi-tenant: each request must carry x-mlflow-workspace with
a namespace that has opendatahub.io/dashboard=true, or the server answers
400 "Workspace context is required for this request."

The upstream client has its own workspace feature, but it first probes the
server's /server-info and /server-features endpoints to decide whether
workspaces are supported. This build of the server does not expose them (404),
so setting MLFLOW_WORKSPACE makes the client refuse with:

    Active workspace '<ns>' cannot be used. MLflow could not determine whether
    the server supports workspaces...

Rather than pin a forked client, this plugin uses MLflow's documented
`mlflow.request_header_provider` entry point to add the header directly, driven
by RHOAI_MLFLOW_WORKSPACE. MLFLOW_WORKSPACE is deliberately left unset so the
probe never runs.
"""

import os

from mlflow.tracking.request_header.abstract_request_header_provider import (
    RequestHeaderProvider,
)

ENV_VAR = "RHOAI_MLFLOW_WORKSPACE"


class RHOAIWorkspaceHeaderProvider(RequestHeaderProvider):
    def in_context(self):
        return bool(os.environ.get(ENV_VAR, "").strip())

    def request_headers(self):
        return {"x-mlflow-workspace": os.environ[ENV_VAR].strip()}
