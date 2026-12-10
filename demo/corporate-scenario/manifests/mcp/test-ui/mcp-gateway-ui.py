"""MCP Gateway Protocol Tester - Streamlit UI."""

import argparse
import base64
import contextlib
import json
import os
import sys
import time

import requests
import streamlit as st
import streamlit.components.v1 as components

# ---------------------------------------------------------------------------
# CLI args
# ---------------------------------------------------------------------------

parser = argparse.ArgumentParser()
parser.add_argument("--url", default=os.environ.get("MCP_GATEWAY_URL", ""))
args, _ = parser.parse_known_args()

# ---------------------------------------------------------------------------
# Page config
# ---------------------------------------------------------------------------

st.set_page_config(
    page_title="MCP Gateway Tester",
    page_icon="\U0001f527",
    layout="wide",
)

# ---------------------------------------------------------------------------
# Session state defaults
# ---------------------------------------------------------------------------

_DEFAULTS = {
    "session_id": None,
    "cookies": {},
    "tools": [],
    "server_info": None,
    "steps": [],
    "token": None,
    "token_claims": None,
    "last_call_result": None,
    "last_call_tool": None,
    "last_trace_id": None,
    "trace_ids": [],
}
for k, v in _DEFAULTS.items():
    if k not in st.session_state:
        st.session_state[k] = v

# ---------------------------------------------------------------------------
# HTTP helpers
# ---------------------------------------------------------------------------

COMMON_HEADERS = {
    "Content-Type": "application/json",
    "Accept": "application/json, text/event-stream",
}


def mcp_post(url, body, session_id=None, token=None, cookies=None):
    headers = dict(COMMON_HEADERS)
    if session_id:
        headers["mcp-session-id"] = session_id
    if token:
        headers["Authorization"] = f"Bearer {token}"

    resp = requests.post(
        url,
        json=body,
        headers=headers,
        cookies=cookies or {},
        timeout=30,
        verify=False,
    )
    if resp.cookies:
        st.session_state.cookies.update(dict(resp.cookies))
    return resp


def _parse_sse(text):
    for line in text.strip().splitlines():
        if line.startswith("data: "):
            try:
                return json.loads(line[6:])
            except json.JSONDecodeError:
                continue
    return json.loads(text)


def _safe_parse(resp):
    ct = resp.headers.get("Content-Type", "")
    try:
        if "text/event-stream" in ct:
            return _parse_sse(resp.text)
        return resp.json()
    except (json.JSONDecodeError, ValueError):
        if resp.status_code >= 400:
            return {"error": f"HTTP {resp.status_code}", "message": resp.text[:200] or "(empty body)"}
        return {"error": "Invalid response", "message": resp.text[:200] or "(empty body)"}


# ---------------------------------------------------------------------------
# Token helpers
# ---------------------------------------------------------------------------


def get_keycloak_token(issuer_url, client_id, username, password, scope, client_secret=None):
    token_url = f"{issuer_url}/protocol/openid-connect/token"
    form = {
        "grant_type": "password",
        "client_id": client_id,
        "username": username,
        "password": password,
        "scope": scope,
    }
    # Confidential clients (publicClient: false) must send the secret, otherwise
    # Keycloak answers 401 unauthorized_client. Public clients leave it empty.
    if client_secret:
        form["client_secret"] = client_secret
    resp = requests.post(
        token_url,
        data=form,
        verify=False,
        timeout=15,
    )
    if not resp.ok:
        # Keycloak puts the real reason in the body. raise_for_status() alone
        # surfaces only "400 Client Error: Bad Request", which hides whether the
        # problem was the scope, the password or the client secret.
        try:
            err = resp.json()
            detail = ": ".join(
                x for x in (err.get("error"), err.get("error_description")) if x
            )
        except ValueError:
            detail = resp.text[:300]
        raise RuntimeError(f"HTTP {resp.status_code} from Keycloak - {detail}")
    return resp.json()["access_token"]


def decode_jwt_claims(token):
    parts = token.split(".")
    if len(parts) < 2:
        return {}
    payload = parts[1]
    payload += "=" * (4 - len(payload) % 4)
    return json.loads(base64.b64decode(payload))


# ---------------------------------------------------------------------------
# Protocol flow
# ---------------------------------------------------------------------------


def run_discovery(url, token=None):
    steps = []
    mcp_url = url.rstrip("/")
    if not mcp_url.endswith("/mcp"):
        mcp_url += "/mcp"

    # Step 1 - Initialize
    init_body = {
        "jsonrpc": "2.0",
        "id": 1,
        "method": "initialize",
        "params": {
            "protocolVersion": "2025-06-18",
            "capabilities": {},
            "clientInfo": {"name": "mcp-gateway-ui", "version": "1.0"},
        },
    }
    try:
        resp = mcp_post(
            mcp_url,
            init_body,
            token=token,
            cookies=st.session_state.cookies,
        )
        data = _safe_parse(resp)
        sid = resp.headers.get("Mcp-Session-Id") or resp.headers.get("mcp-session-id")
        if sid:
            st.session_state.session_id = sid
        init_ok = "result" in data
        st.session_state.server_info = data.get("result", {}).get("serverInfo")
        steps.append({
            "name": "Initialize",
            "method": "initialize",
            "status": resp.status_code,
            "ok": init_ok,
            "request": init_body,
            "response": data,
        })
        if not init_ok:
            st.session_state.steps = steps
            return steps
    except Exception as e:
        steps.append({"name": "Initialize", "method": "initialize", "ok": False, "error": str(e)})
        st.session_state.steps = steps
        return steps

    # Step 2 - Notify initialized
    notify_body = {"jsonrpc": "2.0", "method": "notifications/initialized"}
    try:
        resp = mcp_post(
            mcp_url,
            notify_body,
            session_id=st.session_state.session_id,
            token=token,
            cookies=st.session_state.cookies,
        )
        steps.append({
            "name": "Notify",
            "method": "notifications/initialized",
            "status": resp.status_code,
            "ok": resp.status_code in (200, 202, 204),
            "request": notify_body,
            "response": resp.text[:200] if resp.text else "(empty)",
        })
    except Exception as e:
        steps.append({"name": "Notify", "method": "notifications/initialized", "ok": False, "error": str(e)})

    # Step 3 - List tools
    list_body = {"jsonrpc": "2.0", "id": 2, "method": "tools/list"}
    try:
        resp = mcp_post(
            mcp_url,
            list_body,
            session_id=st.session_state.session_id,
            token=token,
            cookies=st.session_state.cookies,
        )
        data = _safe_parse(resp)
        tools = data.get("result", {}).get("tools", [])
        st.session_state.tools = tools
        steps.append({
            "name": "List Tools",
            "method": "tools/list",
            "status": resp.status_code,
            "ok": len(tools) > 0,
            "request": list_body,
            "response": data,
            "tool_count": len(tools),
        })
    except Exception as e:
        steps.append({"name": "List Tools", "method": "tools/list", "ok": False, "error": str(e)})
        st.session_state.steps = steps
        return steps

    # Step 4 - Auto-call a tool
    tool_name, tool_args = _pick_auto_tool(st.session_state.tools)
    call_body = {
        "jsonrpc": "2.0",
        "id": 3,
        "method": "tools/call",
        "params": {"name": tool_name, "arguments": tool_args},
    }
    try:
        resp = mcp_post(
            mcp_url,
            call_body,
            session_id=st.session_state.session_id,
            token=token,
            cookies=st.session_state.cookies,
        )
        data = _safe_parse(resp)
        has_content = bool(data.get("result", {}).get("content"))
        steps.append({
            "name": "Call Tool",
            "method": f"tools/call ({tool_name})",
            "status": resp.status_code,
            "ok": has_content,
            "request": call_body,
            "response": data,
        })
    except Exception as e:
        steps.append({"name": "Call Tool", "method": "tools/call", "ok": False, "error": str(e)})

    st.session_state.steps = steps
    return steps


def _pick_auto_tool(tools):
    tool_map = {t["name"]: t for t in tools}
    if "risk_calculate_dti" in tool_map:
        return "risk_calculate_dti", {"monthly_income": 8000, "monthly_debts": 2400}
    if "test1_greet" in tool_map:
        return "test1_greet", {"name": "MCP Gateway UI"}
    if tools:
        first = tools[0]
        default_args = {}
        for p_name, p_info in first.get("inputSchema", {}).get("properties", {}).items():
            if p_info.get("type") == "number":
                default_args[p_name] = 0
            else:
                default_args[p_name] = ""
        return first["name"], default_args
    return "unknown", {}


def call_tool(url, tool_name, tool_args, token=None):
    mcp_url = url.rstrip("/")
    if not mcp_url.endswith("/mcp"):
        mcp_url += "/mcp"

    body = {
        "jsonrpc": "2.0",
        "id": 99,
        "method": "tools/call",
        "params": {"name": tool_name, "arguments": tool_args},
    }
    resp = mcp_post(
        mcp_url,
        body,
        session_id=st.session_state.session_id,
        token=token,
        cookies=st.session_state.cookies,
    )
    return _safe_parse(resp)


_HTTP_STATUS_LABELS = {
    400: "Bad Request",
    401: "Unauthorized - Enable Authentication in the sidebar and get a token first",
    403: "Forbidden - Token lacks required permissions for this operation",
    404: "Not Found - Check the MCP Gateway URL",
    500: "Internal Server Error",
    502: "Bad Gateway - MCP backend server may be down",
    503: "Service Unavailable",
}


def _step_error_text(step):
    if step.get("error"):
        return step["error"]
    status = step.get("status")
    resp = step.get("response", {})
    if isinstance(resp, dict) and resp.get("message"):
        label = f"HTTP {status} - {resp['error']}" if resp.get("error") else f"HTTP {status}"
        return f"{label}\n\n{resp['message']}"
    if status and status in _HTTP_STATUS_LABELS:
        return f"HTTP {status} - {_HTTP_STATUS_LABELS[status]}"
    if status:
        return f"HTTP {status}"
    return "FAIL"


# ---------------------------------------------------------------------------
# MLflow tracing (optional, fail-soft)
# ---------------------------------------------------------------------------
#
# Every MCP call the UI makes is emitted as an MLflow span, so the protocol flow
# shows up as a trace next to the rest of the RHOAI AI-engineering telemetry.
#
# RHOAI's MLflow is multi-tenant: a "workspace" maps 1:1 to a namespace that
# carries opendatahub.io/dashboard=true, and the server authorises with a
# SelfSubjectAccessReview (MLFLOW_K8S_AUTH_AUTHORIZATION_MODE=self_subject_access_review)
# against mlflow.kubeflow.org resources. So the pod's ServiceAccount needs the
# mlflow-operator-mlflow-integration ClusterRole bound in that namespace, the
# same way the workbench ServiceAccounts get it - otherwise every call is
# PERMISSION_DENIED.
#
# Everything here is best-effort: if MLflow is unreachable, unauthorised or not
# configured, the tester keeps working and just reports tracing as off.

_NS_PATH = "/run/secrets/kubernetes.io/serviceaccount/namespace"
_SA_TOKEN_PATH = "/run/secrets/kubernetes.io/serviceaccount/token"


def _read_file(path):
    try:
        with open(path) as fh:
            return fh.read().strip()
    except Exception:
        return ""


@st.cache_resource(show_spinner=False)
def init_tracing():
    """Configure MLflow once per process. Returns a status dict, never raises."""
    uri = os.environ.get("MLFLOW_TRACKING_URI", "").strip()
    if not uri:
        return {"enabled": False, "reason": "MLFLOW_TRACKING_URI not set"}
    try:
        os.environ.setdefault("MLFLOW_TRACKING_INSECURE_TLS", "true")

        workspace = (
            os.environ.get("RHOAI_MLFLOW_WORKSPACE")
            or os.environ.get("MLFLOW_WORKSPACE")
            or _read_file(_NS_PATH)
        )
        if workspace:
            # The header goes on via the rhoai-mlflow-ws plugin. MLFLOW_WORKSPACE
            # must stay unset: the client would probe /server-info and
            # /server-features (404 on this server) and then refuse to run.
            os.environ["RHOAI_MLFLOW_WORKSPACE"] = workspace
            os.environ.pop("MLFLOW_WORKSPACE", None)

        if not os.environ.get("MLFLOW_TRACKING_TOKEN"):
            sa_token = _read_file(_SA_TOKEN_PATH)
            if sa_token:
                os.environ["MLFLOW_TRACKING_TOKEN"] = sa_token

        import mlflow  # imported lazily so the UI runs without mlflow installed

        mlflow.set_tracking_uri(uri)
        experiment = os.environ.get("MLFLOW_EXPERIMENT", "mcp-gateway")
        mlflow.set_experiment(experiment)
        return {
            "enabled": True,
            "reason": "ok",
            "uri": uri,
            "workspace": workspace or "(default)",
            "experiment": experiment,
            "version": getattr(mlflow, "__version__", "?"),
        }
    except Exception as exc:  # unreachable, unauthorised, missing package...
        return {"enabled": False, "reason": f"{type(exc).__name__}: {exc}"[:300]}


TRACING = init_tracing()


@contextlib.contextmanager
def span(name, span_type="UNKNOWN", inputs=None, attributes=None):
    """Open an MLflow span, or yield None when tracing is off."""
    if not TRACING.get("enabled"):
        yield None
        return
    try:
        import mlflow

        cm = mlflow.start_span(name=name, span_type=span_type)
    except Exception:
        yield None
        return
    try:
        with cm as active:
            try:
                if inputs is not None:
                    active.set_inputs(inputs)
                for key, value in (attributes or {}).items():
                    active.set_attribute(key, value)
            except Exception:
                pass
            yield active
    except Exception:
        # a tracing failure must never break the protocol test
        yield None


def _set_outputs(active, value):
    if active is None:
        return
    try:
        active.set_outputs(value)
    except Exception:
        pass


def _remember_trace():
    """Stash the id of the trace just produced so the UI can show it."""
    if not TRACING.get("enabled"):
        return
    try:
        import mlflow

        trace_id = None
        for getter in ("get_last_active_trace_id", "get_last_active_trace"):
            fn = getattr(mlflow, getter, None)
            if fn is None:
                continue
            got = fn()
            trace_id = got if isinstance(got, str) else getattr(got, "info", None) and got.info.trace_id
            if trace_id:
                break
        if trace_id:
            st.session_state.last_trace_id = trace_id
            st.session_state.trace_ids = ([trace_id] + st.session_state.get("trace_ids", []))[:10]
    except Exception:
        pass


# --- instrument the transport, so span durations are the real HTTP durations ---

_mcp_post_untraced = mcp_post


def mcp_post(url, body, session_id=None, token=None, cookies=None):  # noqa: F811
    method = (body or {}).get("method", "unknown")
    attrs = {
        "mcp.method": method,
        "mcp.url": url,
        "mcp.authenticated": bool(token),
        "mcp.session_present": bool(session_id),
    }
    with span(f"mcp.{method}", "TOOL", inputs=body, attributes=attrs) as active:
        started = time.time()
        resp = _mcp_post_untraced(url, body, session_id=session_id, token=token, cookies=cookies)
        if active is not None:
            try:
                active.set_attribute("http.status_code", resp.status_code)
                active.set_attribute("http.duration_ms", round((time.time() - started) * 1000, 1))
            except Exception:
                pass
            try:
                _set_outputs(active, _safe_parse(resp))
            except Exception:
                _set_outputs(active, {"status": resp.status_code})
        return resp


_run_discovery_untraced = run_discovery


def run_discovery(url, token=None):  # noqa: F811
    with span(
        "mcp.discovery",
        "CHAIN",
        inputs={"gateway_url": url, "authenticated": bool(token)},
        attributes={"mcp.flow": "initialize+notify+tools/list"},
    ) as active:
        steps = _run_discovery_untraced(url, token=token)
        _set_outputs(active, {
            "steps": [
                {"name": s.get("name"), "ok": s.get("ok"), "status": s.get("status")}
                for s in (steps or [])
            ],
            "tools_found": len(st.session_state.get("tools") or []),
            "server": (st.session_state.get("server_info") or {}).get("name"),
        })
    _remember_trace()
    return steps


_call_tool_untraced = call_tool


def call_tool(url, tool_name, tool_args, token=None):  # noqa: F811
    with span(
        f"mcp.tool.{tool_name}",
        "TOOL",
        inputs={"tool": tool_name, "arguments": tool_args},
        attributes={"mcp.tool": tool_name, "mcp.authenticated": bool(token)},
    ) as active:
        result = _call_tool_untraced(url, tool_name, tool_args, token=token)
        _set_outputs(active, result)
    _remember_trace()
    return result


# ---------------------------------------------------------------------------
# Sidebar
# ---------------------------------------------------------------------------

with st.sidebar:
    st.title("Configuration")

    gateway_url = st.text_input("MCP Gateway URL", value=args.url, placeholder="http://mcp.apps.example.com")

    st.divider()

    auth_enabled = st.checkbox("Enable Authentication")

    if auth_enabled:
        keycloak_issuer = st.text_input(
            "Keycloak Issuer URL",
            value=os.environ.get("KEYCLOAK_ISSUER", ""),
            placeholder="https://sso.apps.example.com/realms/mcp",
        )
        client_id = st.text_input("Client ID", value=os.environ.get("KEYCLOAK_CLIENT_ID", "mcp-gateway"))
        client_secret = st.text_input(
            "Client Secret",
            value="",
            type="password",
            help="Required for confidential clients (publicClient: false). Leave empty for public clients.",
        )
        # Defaults come from the environment so the sidebar matches the cluster it
        # is deployed on. The password stays blank on purpose - it is a credential,
        # so it is typed in, not baked into the Deployment.
        username = st.text_input("Username", value=os.environ.get("KEYCLOAK_USERNAME", "mcp"))
        password = st.text_input("Password", value="", type="password")
        scope = st.text_input(
            "Scope",
            value=os.environ.get("KEYCLOAK_SCOPE", "openid roles"),
            help="Only scopes the realm actually defines. A scope the realm does not "
                 "have (e.g. \"groups\" on a default RHBK realm) makes the token call "
                 "fail with 400 invalid_scope.",
        )

        if st.button("Get Token", use_container_width=True):
            try:
                token = get_keycloak_token(
                    keycloak_issuer, client_id, username, password, scope,
                    client_secret=client_secret or None,
                )
                st.session_state.token = token
                st.session_state.token_claims = decode_jwt_claims(token)
                st.success("Token obtained")
            except Exception as e:
                st.error(f"Token error: {e}")

        # An OpenShift token works too when the gateway's AuthPolicy accepts
        # kubernetesTokenReview alongside Keycloak JWT - that is how users who
        # live in an HTPasswd IdP (and so have no Keycloak account) authenticate.
        with st.expander("Or paste a bearer token", expanded=False):
            pasted = st.text_area(
                "Bearer token",
                placeholder="oc whoami -t",
                height=80,
                label_visibility="collapsed",
            )
            if st.button("Use this token", use_container_width=True):
                if pasted.strip():
                    st.session_state.token = pasted.strip()
                    st.session_state.token_claims = decode_jwt_claims(pasted.strip())
                    st.success("Token set")
                else:
                    st.warning("Paste a token first")

        if st.session_state.token:
            claims = st.session_state.token_claims or {}
            st.caption(f"User: `{claims.get('preferred_username', '?')}`")
            # Keycloak puts REALM roles in realm_access.roles and per-client
            # roles in resource_access. A default RHBK realm with the "roles"
            # scope fills the first and leaves the second empty, so reading only
            # resource_access showed nothing at all.
            realm_roles = (claims.get("realm_access") or {}).get("roles", [])
            if realm_roles:
                st.caption(f"Realm roles: `{', '.join(sorted(realm_roles))}`")
            groups = claims.get("groups", [])
            if groups:
                st.caption(f"Groups: `{', '.join(groups)}`")
            else:
                st.caption("Groups: _none in token_")
            ra = claims.get("resource_access") or {}
            with st.expander("Token claims", expanded=False):
                st.json({k: claims.get(k) for k in
                         ("preferred_username", "iss", "aud", "azp", "exp",
                          "realm_access", "resource_access", "groups", "scope")
                         if claims.get(k) is not None})
                if not ra:
                    st.caption("resource_access is empty - this client defines no client-specific roles.")
                # The gateway's AuthPolicy validates the JWT issuer and defines NO
                # authorization rules, and MCPVirtualServer has no role fields, so
                # none of the claims above restrict which tools are returned. Say
                # so here rather than letting the panel imply otherwise.
                st.caption(
                    "Note: these claims are not used to filter tools. The gateway "
                    "AuthPolicy only authenticates; every valid token sees the full "
                    "tool list."
                )

    st.divider()
    st.subheader("MLflow tracing")
    if TRACING.get("enabled"):
        st.success("Tracing on")
        st.caption(f"workspace `{TRACING.get('workspace')}` - experiment `{TRACING.get('experiment')}`")
        st.caption(f"mlflow `{TRACING.get('version')}`")
        if st.session_state.get("last_trace_id"):
            st.caption("Last trace")
            st.code(st.session_state["last_trace_id"], language=None)
        if st.session_state.get("trace_ids"):
            with st.expander(f"Recent traces ({len(st.session_state['trace_ids'])})", expanded=False):
                for tid in st.session_state["trace_ids"]:
                    st.code(tid, language=None)
    else:
        st.info("Tracing off")
        st.caption(TRACING.get("reason", ""))

    st.divider()
    st.caption("MCP Gateway Protocol Tester")
    st.caption("[Guide](https://rh-aiservices-bu.github.io/mcp-gateway-guide/) | "
               "[Source](https://github.com/rh-aiservices-bu/mcp-gateway-guide)")


# ---------------------------------------------------------------------------
# Main area
# ---------------------------------------------------------------------------

st.title("MCP Gateway Protocol Tester")

if not gateway_url:
    st.info("Enter the MCP Gateway URL in the sidebar to get started.")
    st.stop()

# Run discovery button
col_btn, col_url = st.columns([1, 3])
with col_btn:
    run_clicked = st.button("Run Discovery", type="primary", use_container_width=True)
with col_url:
    st.code(f"{gateway_url}/mcp", language=None)

if run_clicked:
    with st.spinner("Running MCP protocol flow..."):
        token = st.session_state.token if auth_enabled else None
        run_discovery(gateway_url, token=token)

# ---------------------------------------------------------------------------
# Protocol flow status cards
# ---------------------------------------------------------------------------

if st.session_state.steps:
    st.subheader("Protocol Flow")

    cols = st.columns(4)
    step_labels = ["Initialize", "Notify", "List Tools", "Call Tool"]
    step_icons = ["\U0001f91d", "\U0001f514", "\U0001f4cb", "\U000026a1"]

    for i, col in enumerate(cols):
        with col:
            if i < len(st.session_state.steps):
                step = st.session_state.steps[i]
                if step["ok"]:
                    st.success(f"{step_icons[i]} **{step['name']}**\n\nHTTP {step.get('status', '?')} - PASS")
                else:
                    st.error(f"{step_icons[i]} **{step['name']}**\n\n{_step_error_text(step)}")
            else:
                st.info(f"{step_icons[i]} **{step_labels[i]}**\n\nPending")

    # Step details
    for step in st.session_state.steps:
        with st.expander(f"Step: {step['name']} ({step['method']})", expanded=False):
            c1, c2 = st.columns(2)
            with c1:
                st.caption("Request")
                st.json(step.get("request", {}))
            with c2:
                st.caption("Response")
                resp = step.get("response", step.get("error", ""))
                if isinstance(resp, dict):
                    st.json(resp)
                else:
                    st.code(str(resp)[:500])

    # Summary metrics
    st.divider()
    m1, m2, m3, m4 = st.columns(4)
    passed = sum(1 for s in st.session_state.steps if s["ok"])
    total = len(st.session_state.steps)
    with m1:
        st.metric("Steps", f"{passed}/{total}")
    with m2:
        tool_count = next((s.get("tool_count", 0) for s in st.session_state.steps if s["name"] == "List Tools"), 0)
        st.metric("Tools Found", tool_count)
    with m3:
        sid = st.session_state.session_id or ""
        st.metric("Session", sid[:16] + "..." if len(sid) > 16 else sid or "-")
    with m4:
        si = st.session_state.server_info or {}
        st.metric("Server", si.get("name", "-"))

    # Streamlit renders the sidebar before this point, so a trace id recorded
    # during the run only reaches the sidebar on the next rerun. Show it here
    # too, where it is visible straight away.
    if TRACING.get("enabled") and st.session_state.get("last_trace_id"):
        st.caption(
            f"MLflow trace `{st.session_state['last_trace_id']}` "
            f"- experiment `{TRACING.get('experiment')}` "
            f"- workspace `{TRACING.get('workspace')}`"
        )

# ---------------------------------------------------------------------------
# Tool catalog
# ---------------------------------------------------------------------------

if st.session_state.tools:
    st.subheader(f"Tool Catalog ({len(st.session_state.tools)} tools)")

    for tool in st.session_state.tools:
        name = tool["name"]
        desc = tool.get("description", "")
        schema = tool.get("inputSchema", {})
        props = schema.get("properties", {})
        required = schema.get("required", [])

        with st.expander(f"`{name}` - {desc[:80]}"):
            if props:
                rows = []
                for p_name, p_info in props.items():
                    rows.append({
                        "Parameter": p_name,
                        "Type": p_info.get("type", "?"),
                        "Required": "yes" if p_name in required else "",
                        "Description": p_info.get("description", ""),
                    })
                st.table(rows)

            default_args = {}
            for p_name, p_info in props.items():
                if p_info.get("type") == "number":
                    default_args[p_name] = 0
                elif p_info.get("type") == "boolean":
                    default_args[p_name] = False
                else:
                    default_args[p_name] = ""

            args_input = st.text_area(
                "Arguments (JSON)",
                value=json.dumps(default_args, indent=2),
                height=100,
                key=f"args_{name}",
            )

            if st.button(f"Call {name}", key=f"call_{name}"):
                try:
                    parsed_args = json.loads(args_input)
                    token = st.session_state.token if auth_enabled else None
                    result = call_tool(gateway_url, name, parsed_args, token=token)
                    st.session_state.last_call_result = result
                    st.session_state.last_call_tool = name

                    content = result.get("result", {}).get("content", [])
                    if content:
                        for item in content:
                            st.code(item.get("text", str(item)), language="json")
                    elif "error" in result:
                        st.error(json.dumps(result["error"], indent=2))
                    else:
                        st.json(result)
                except json.JSONDecodeError as e:
                    st.error(f"Invalid JSON: {e}")
                except Exception as e:
                    st.error(f"Call failed: {e}")

# ---------------------------------------------------------------------------
# Interactive flow visualizer
# ---------------------------------------------------------------------------

st.divider()
st.subheader("How It Works")
st.markdown(
    "Interactive animated architecture flow for the MCP Gateway. "
    "Explore three flows: **Tool Discovery**, **Prefix Routing**, and **Progressive Discovery**. "
    "Click components and step through the animation to see how requests travel through the gateway."
)

components.iframe(
    "https://noyitz.github.io/ai-gateway-docs/mcp-gateway/",
    height=850,
    scrolling=True,
)
