#!/usr/bin/env python3
"""Checks the Helm chart (deploy/helm/ringstore) without a cluster: `helm lint`, and `helm template` with
several sets of values, whose output is parsed as YAML and compared with what the values must give.
Writes build/helm_check.xml (JUnit); the exit code is the verdict, and the XML is checked as well.

    python3 -I tools/helm_check.py
"""
import re
import subprocess
import sys
import time
import xml.etree.ElementTree as ET
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
CHART = ROOT / "deploy" / "helm" / "ringstore"
BASE = ["--set", "image.repository=reg.example/ringstore", "--set", "tls.existingSecret=rs-tls"]
API = ["--set", "api.enabled=true", "--set", "api.existingSecret=rs-api-tls"]


def helm(*args):
    return subprocess.run(["helm", *args], capture_output=True, text=True)


def render(*values, release="rs", namespace="ns1"):
    """The objects `helm template` makes, as a list of dicts; raises on a helm error."""
    r = helm("template", release, str(CHART), "--namespace", namespace, *values)
    if r.returncode:
        raise RuntimeError(r.stderr.strip())
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def kinds(objs):
    return sorted(o["kind"] for o in objs)


def one(objs, kind, name=None):
    found = [o for o in objs if o["kind"] == kind and (name is None or o["metadata"]["name"] == name)]
    assert len(found) == 1, f"{len(found)} objects of kind {kind}{' ' + name if name else ''}: {kinds(objs)}"
    return found[0]


def args_of(objs):
    return one(objs, "StatefulSet")["spec"]["template"]["spec"]["containers"][0]["args"]


def fails(*values, message):
    try:
        render(*values)
    except RuntimeError as e:
        assert message in str(e), f"the error was not the expected one: {e}"
        return
    raise AssertionError("helm template did not fail")


# ---------------------------------------------------------------- cases

def lint():
    r = helm("lint", str(CHART), *BASE)
    assert r.returncode == 0, r.stdout + r.stderr


def needs_image():
    fails("--set", "tls.existingSecret=x", "--set", "image.repository=", message="image.repository must not be empty")


def needs_tls_secret():
    fails(message="tls.existingSecret is required")


def defaults():
    objs = render(*BASE)
    assert kinds(objs) == ["ClusterRole", "ClusterRoleBinding", "PodDisruptionBudget", "Service",
                           "ServiceAccount", "StatefulSet"], kinds(objs)
    svc = one(objs, "Service")
    assert svc["metadata"]["name"] == "rs-ringstore" and svc["spec"]["clusterIP"] == "None"
    assert svc["spec"]["publishNotReadyAddresses"] is True
    sts = one(objs, "StatefulSet")
    assert sts["spec"]["replicas"] == 3 and sts["spec"]["serviceName"] == "rs-ringstore"
    assert sts["metadata"]["namespace"] == "ns1"
    pod = sts["spec"]["template"]["spec"]
    c = pod["containers"][0]
    assert c["image"] == "reg.example/ringstore:0.3.5", c["image"]
    pod_default = one(render("--set", "tls.existingSecret=x"), "StatefulSet")["spec"]["template"]["spec"]
    assert pod_default["containers"][0]["image"] == "ghcr.io/zystem/ringstore:0.3.5"   # the published one
    a = args_of(objs)
    assert "--peer-dns=rs-ringstore.ns1.svc.cluster.local:8443" in a, a
    assert "--step=10" in a and "--raw-retention=1209600" in a and "--retention=2592000" in a
    assert not any(x.startswith("--api-") for x in a), a
    assert "volumeClaimTemplates" not in sts["spec"]
    data = [v for v in pod["volumes"] if v["name"] == "data"]
    assert data and data[0]["emptyDir"]["sizeLimit"] == "512Mi"
    assert pod["volumes"][0]["secret"]["secretName"] == "rs-tls"
    assert pod["securityContext"]["runAsNonRoot"] is True and c["securityContext"]["readOnlyRootFilesystem"] is True
    assert c["readinessProbe"]["exec"]["command"][:3] == ["/ringstore", "ready", "--port=8445"]
    assert "--ready-port=8445" in a, a
    assert c["readinessProbe"]["timeoutSeconds"] == 5 and c["readinessProbe"]["periodSeconds"] == 10
    role = one(objs, "ClusterRole")
    assert role["metadata"]["name"] == "rs-ringstore-ns1"
    assert one(objs, "ClusterRoleBinding")["roleRef"]["name"] == role["metadata"]["name"]
    assert one(objs, "ClusterRoleBinding")["subjects"][0]["namespace"] == "ns1"
    assert one(objs, "PodDisruptionBudget")["spec"]["maxUnavailable"] == 1


def image_tag_and_pull_secrets():
    objs = render(*BASE, "--set", "image.tag=v9", "--set", "imagePullSecrets[0].name=reg")
    pod = one(objs, "StatefulSet")["spec"]["template"]["spec"]
    assert pod["containers"][0]["image"] == "reg.example/ringstore:v9"
    assert pod["imagePullSecrets"] == [{"name": "reg"}]


def api_needs_its_secret():
    fails(*BASE, "--set", "api.enabled=true", message="api.existingSecret is required")


def api_on():
    objs = render(*BASE, *API)
    a = args_of(objs)
    for want in ["--api-port=8444", "--api-client-ca=/api-tls/ca.pem", "--api-cert=/api-tls/tls.crt",
                 "--api-key=/api-tls/tls.key", "--api-allowed-names=front-proxy-client", "--api-max-age=180"]:
        assert want in a, (want, a)
    api = one(objs, "Service", "rs-ringstore-api")
    assert api["spec"]["ports"][0]["port"] == 443 and api["spec"]["ports"][0]["targetPort"] == 8444
    assert "clusterIP" not in api["spec"]
    pod = one(objs, "StatefulSet")["spec"]["template"]["spec"]
    assert {"name": "api-tls", "secret": {"secretName": "rs-api-tls"}} in pod["volumes"]
    assert "APIService" not in kinds(objs)             # not unless asked: it takes metrics-server's place


def api_names():
    objs = render(*BASE, *API, "--set", "api.allowedNames={front-proxy-client,aggregator}")
    assert "--api-allowed-names=front-proxy-client,aggregator" in args_of(objs)


def apiservice():
    fails(*BASE, *API, "--set", "api.apiService.create=true", message="api.apiService.caBundle is required")
    objs = render(*BASE, *API, "--set", "api.apiService.create=true", "--set", "api.apiService.caBundle=QUJD")
    a = one(objs, "APIService")
    assert a["metadata"]["name"] == "v1beta1.metrics.k8s.io"
    assert a["spec"]["service"] == {"name": "rs-ringstore-api", "namespace": "ns1", "port": 443}
    assert a["spec"]["caBundle"] == "QUJD" and a["spec"]["groupPriorityMinimum"] == 100
    assert "insecureSkipTLSVerify" not in a["spec"]


def read_group_off_by_default():
    objs = render(*BASE, *API)
    assert "--api-read" not in args_of(objs)
    assert not [o for o in objs if o["kind"] == "ClusterRole" and o["metadata"]["name"].endswith("-reader")]
    assert "APIService" not in kinds(objs)


def read_group_on():
    objs = render(*BASE, *API, "--set", "api.read.enabled=true")
    assert "--api-read" in args_of(objs)
    role = one(objs, "ClusterRole", "rs-ringstore-ns1-reader")
    assert role["rules"] == [{"apiGroups": ["ringstore.zystem.io"], "resources": ["series", "ranges", "workloads", "nodes", "events"],
                              "verbs": ["list"]}], role["rules"]
    assert "APIService" not in kinds(objs)                  # not unless asked
    objs = render(*BASE, *API, "--set", "api.read.enabled=true", "--set", "api.read.apiService.create=true",
                  "--set", "api.apiService.caBundle=QUJD")
    a = one(objs, "APIService")                             # the one of metrics-server's name is not made
    assert a["metadata"]["name"] == "v1alpha1.ringstore.zystem.io"
    assert a["spec"]["group"] == "ringstore.zystem.io" and a["spec"]["version"] == "v1alpha1"
    assert a["spec"]["service"] == {"name": "rs-ringstore-api", "namespace": "ns1", "port": 443}
    assert a["spec"]["caBundle"] == "QUJD"
    both = render(*BASE, *API, "--set", "api.read.enabled=true", "--set", "api.read.apiService.create=true",
                  "--set", "api.apiService.create=true", "--set", "api.apiService.caBundle=QUJD")
    assert sorted(o["metadata"]["name"] for o in both if o["kind"] == "APIService") == \
        ["v1alpha1.ringstore.zystem.io", "v1beta1.metrics.k8s.io"]


def read_group_needs_the_api_and_a_ca():
    fails(*BASE, "--set", "api.read.enabled=true", message="api.read.enabled needs api.enabled")
    fails(*BASE, *API, "--set", "api.read.enabled=true", "--set", "api.read.apiService.create=true",
          message="api.apiService.caBundle is required when api.read.apiService.create is true")


def persistence():
    objs = render(*BASE, "--set", "persistence.enabled=true", "--set", "persistence.size=5Gi",
                  "--set", "persistence.storageClass=fast")
    sts = one(objs, "StatefulSet")
    claim = sts["spec"]["volumeClaimTemplates"][0]
    assert claim["metadata"]["name"] == "data" and claim["spec"]["resources"]["requests"]["storage"] == "5Gi"
    assert claim["spec"]["storageClassName"] == "fast" and claim["spec"]["accessModes"] == ["ReadWriteOnce"]
    assert not [v for v in sts["spec"]["template"]["spec"]["volumes"] if v["name"] == "data"]
    objs = render(*BASE, "--set", "persistence.enabled=true")
    assert one(objs, "StatefulSet")["spec"]["volumeClaimTemplates"][0]["spec"]["resources"]["requests"]["storage"] == "1536Mi"
    assert "storageClassName" not in one(objs, "StatefulSet")["spec"]["volumeClaimTemplates"][0]["spec"]


def tls_volume(objs):
    sts = one(objs, "StatefulSet")
    return [v for v in sts["spec"]["template"]["spec"]["volumes"] if v["name"] == "tls"][0]["secret"]


def cert_manager():
    cm = ["--set", "tls.certManager.enabled=true", "--set", "tls.certManager.issuerRef.name=my-ca"]
    # an existing Secret: the files keep their names, the CA key is ca.pem unless told otherwise
    sec = tls_volume(render(*BASE))
    assert sec["secretName"] == "rs-tls" and sec["items"][0] == {"key": "ca.pem", "path": "ca.pem"}, sec
    sec = tls_volume(render(*BASE, "--set", "tls.caKey=ca.crt"))
    assert sec["items"][0] == {"key": "ca.crt", "path": "ca.pem"}, sec
    # cert-manager: a Certificate, its Secret, ca.crt mapped to the file ca.pem
    objs = render(*cm)
    cert = one(objs, "Certificate", "rs-ringstore")
    spec = cert["spec"]
    assert spec["secretName"] == "rs-ringstore-tls" and spec["commonName"] == "ringstore", spec
    assert spec["dnsNames"] == ["ringstore"] and spec["issuerRef"] == {"name": "my-ca", "kind": "Issuer", "group": "cert-manager.io"}
    assert set(spec["usages"]) == {"digital signature", "server auth", "client auth"}, spec["usages"]
    assert spec["duration"] == "8760h" and spec["renewBefore"] == "720h", spec
    assert spec["privateKey"]["algorithm"] == "ECDSA" and spec["privateKey"]["size"] == 256
    sec = tls_volume(objs)
    assert sec["secretName"] == "rs-ringstore-tls" and sec["items"][0] == {"key": "ca.crt", "path": "ca.pem"}, sec
    assert "Certificate" not in kinds(render(*BASE))
    objs = render(*cm, "--set", "tls.certManager.issuerRef.kind=ClusterIssuer")
    assert one(objs, "Certificate")["spec"]["issuerRef"]["kind"] == "ClusterIssuer"
    fails(*cm[:2], message="issuerRef.name is required")
    fails(*cm, "--set", "tls.existingSecret=x", message="exclusive")
    fails(*cm, "--set", "tls.certManager.issuerRef.kind=Foo", message="issuerRef")
    # an annotation for a tool that restarts after a renewed certificate
    objs = render(*BASE, "--set-string", "statefulSetAnnotations.reloader\\.stakater\\.com/auto=true")
    assert one(objs, "StatefulSet")["metadata"]["annotations"] == {"reloader.stakater.com/auto": "true"}
    assert "annotations" not in one(render(*BASE), "StatefulSet")["metadata"]


def switches():
    objs = render(*BASE, "--set", "rbac.create=false", "--set", "serviceAccount.create=false",
                  "--set", "podDisruptionBudget.enabled=false", "--set", "serviceAccount.name=mine")
    assert kinds(objs) == ["Service", "StatefulSet"], kinds(objs)
    assert one(objs, "StatefulSet")["spec"]["template"]["spec"]["serviceAccountName"] == "mine"


def names():
    objs = render(*BASE, "--set", "fullnameOverride=metrics", release="x", namespace="mon")
    assert one(objs, "StatefulSet")["metadata"]["name"] == "metrics"
    assert one(objs, "ClusterRole")["metadata"]["name"] == "metrics-mon"
    objs = render(*BASE, release="ringstore")           # a release named like the chart: no "ringstore-ringstore"
    assert one(objs, "StatefulSet")["metadata"]["name"] == "ringstore"


def config_values():
    objs = render(*BASE, "--set", "config.step=15", "--set", "config.retention=100", "--set", "clusterDomain=lab.local",
                  "--set", "extraArgs={--bind=10.0.0.1}", "--set", "replicaCount=2")
    a = args_of(objs)
    assert "--step=15" in a and "--retention=100" in a and "--bind=10.0.0.1" in a
    assert "--peer-dns=rs-ringstore.ns1.svc.lab.local:8443" in a
    assert one(objs, "StatefulSet")["spec"]["replicas"] == 2


def signals_and_events_are_always_on():
    objs = render(*BASE)
    a = args_of(objs)
    assert not [x for x in a if x.startswith("--signals") or x == "--events"], a      # the switches are gone
    assert "--event-retention=31536000" in a, a
    role = one(objs, "ClusterRole", "rs-ringstore-ns1")
    pods = [r for r in role["rules"] if r["resources"] == ["pods"]][0]
    assert pods["verbs"] == ["list", "watch"], pods                  # the pod watch of the events log
    assert "--event-retention=86400" in args_of(render(*BASE, "--set", "events.retention=86400"))
    # the values of the removed switches are refused by the schema, not ignored in silence
    fails(*BASE, "--set", "config.signals={crate}", message="signals")
    fails(*BASE, "--set", "events.enabled=true", message="enabled")


def schema_refuses():
    for bad in (["--set", "typo=1"], ["--set", "replicaCount=0"], ["--set", "api.port=70000"],
                ["--set", "image.pullPolicy=Sometimes"], ["--set", "config.nope=1"]):
        try:
            render(*BASE, *bad)
        except RuntimeError:
            continue
        raise AssertionError(f"values {bad} were accepted")


def every_option_is_one_the_program_reads():
    """The chart must not pass an option that `ringstore run` does not know."""
    source = (ROOT / "src" / "ringstore.nim").read_text()
    objs = render(*BASE, *API)
    for a in args_of(objs):
        m = re.match(r"--([a-z-]+)(=|$)", a)
        if not m:
            continue
        name = m.group(1)
        assert f'"{name}"' in source, f"--{name} is in the chart but ringstore.nim has no \"{name}\""


def readiness_probe_timeout():
    objs = render(*BASE, "--set", "readinessProbe.timeoutSeconds=2")
    c = one(objs, "StatefulSet")["spec"]["template"]["spec"]["containers"][0]
    assert c["readinessProbe"]["timeoutSeconds"] == 2, c["readinessProbe"]
    fails(*BASE, "--set", "readinessProbe.timeoutSeconds=0", message="/readinessProbe/timeoutSeconds")
    fails(*BASE, "--set", "readinessProbe.timeout=3", message="readinessProbe")


def api_port_is_not_a_fixed_port():
    for port in ("8443", "8445"):
        fails(*BASE, "--set", "api.enabled=true", "--set", "api.existingSecret=x", "--set", f"api.port={port}",
              message="api.port must not be")


CASES = [lint, needs_image, needs_tls_secret, defaults, image_tag_and_pull_secrets, api_needs_its_secret, api_on,
         api_names, apiservice, read_group_off_by_default, read_group_on, read_group_needs_the_api_and_a_ca,
         persistence, cert_manager, switches, names, config_values, signals_and_events_are_always_on, schema_refuses,
         every_option_is_one_the_program_reads, readiness_probe_timeout, api_port_is_not_a_fixed_port]


def main():
    out = ROOT / "build" / "helm_check.xml"
    out.parent.mkdir(exist_ok=True)
    suite = ET.Element("testsuite", name="helm_check")
    failed = 0
    for case in CASES:
        t0 = time.time()
        tc = ET.SubElement(suite, "testcase", name=case.__name__.replace("_", " "))
        try:
            case()
        except Exception as e:                       # AssertionError, RuntimeError, a missing key
            failed += 1
            ET.SubElement(tc, "failure", message=f"{type(e).__name__}: {e}"[:500]).text = repr(e)
            print(f"FAIL {case.__name__}: {e}", file=sys.stderr)
        tc.set("time", f"{time.time() - t0:.3f}")
    suite.set("tests", str(len(CASES)))
    suite.set("failures", str(failed))
    ET.ElementTree(ET.Element("testsuites")).getroot().append(suite)
    root = ET.Element("testsuites")
    root.append(suite)
    ET.ElementTree(root).write(out, encoding="utf-8", xml_declaration=True)
    # the XML is the verdict as well: read it back
    got = ET.parse(out).getroot().find("testsuite")
    bad = [tc.get("name") for tc in got.iter("testcase") if tc.find("failure") is not None]
    print(f"helm_check: {len(CASES)} cases, {len(bad)} not passed")
    sys.exit(1 if failed or bad else 0)


if __name__ == "__main__":
    main()
