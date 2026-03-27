import json
import boto3
import base64
import re
import tempfile
import os
import urllib3


def get_eks_token(cluster_name, region):
    from botocore.signers import RequestSigner
    from botocore.model import ServiceId

    session = boto3.Session()
    client = session.client("sts", region_name=region, endpoint_url=f"https://sts.{region}.amazonaws.com")
    service_id = client.meta.service_model.service_id

    signer = RequestSigner(service_id, region, "sts",
                           "v4", session.get_credentials(), session.events)

    params = {
        "method": "GET",
        "url": f"https://sts.{region}.amazonaws.com/?Action=GetCallerIdentity&Version=2011-06-15",
        "body": {},
        "headers": {"x-k8s-aws-id": cluster_name},
        "context": {},
    }

    signed_url = signer.generate_presigned_url(
        params, region_name=region, expires_in=60, operation_name=""
    )
    return "k8s-aws-v1." + base64.urlsafe_b64encode(signed_url.encode()).decode().rstrip("=")


_cluster_cache = {}

def get_cluster_info(cluster, region):
    key = f"{cluster}:{region}"
    if key not in _cluster_cache:
        eks = boto3.client("eks", region_name=region)
        info = eks.describe_cluster(name=cluster)["cluster"]
        ca_pem = base64.b64decode(info["certificateAuthority"]["data"])
        ca_file = tempfile.NamedTemporaryFile(delete=False, suffix=".crt")
        ca_file.write(ca_pem)
        ca_file.close()
        _cluster_cache[key] = {
            "endpoint": info["endpoint"],
            "ca_file": ca_file.name,
        }
    return _cluster_cache[key]


def k8s_request(method, path, cluster, region, body=None):
    info = get_cluster_info(cluster, region)
    http = urllib3.PoolManager(ca_certs=info["ca_file"])
    token = get_eks_token(cluster, region)
    headers = {"Authorization": f"Bearer {token}", "Content-Type": "application/json"}
    url = f"{info['endpoint']}{path}"
    if body:
        resp = http.request(method, url, headers=headers, body=json.dumps(body))
    else:
        resp = http.request(method, url, headers=headers)
    return resp.status, json.loads(resp.data.decode()) if resp.data else {}


def create_pod(username, config):
    """Create an SSM agent Job for a developer."""
    safe_name = re.sub(r"[^a-z0-9-]", "-", username.lower())[:50]
    job_name = f"ssm-{safe_name}"

    job = {
        "apiVersion": "batch/v1",
        "kind": "Job",
        "metadata": {
            "name": job_name,
            "namespace": config["namespace"],
            "labels": {"app": "ssm-agent", "user": safe_name},
        },
        "spec": {
            "ttlSecondsAfterFinished": 60,
            "activeDeadlineSeconds": config["session_ttl"],
            "backoffLimit": 0,
            "template": {
                "metadata": {"labels": {"app": "ssm-agent", "user": safe_name}},
                "spec": {
                    "serviceAccountName": config["service_account"],
                    "restartPolicy": "Never",
                    "terminationGracePeriodSeconds": 30,
                    "containers": [
                        {
                            "name": "ssm-agent",
                            "image": config["ecr_image"],
                            "env": [
                                {"name": "AWS_REGION", "value": config["region"]},
                                {"name": "INSTANCE_NAME", "value": f"ssm-{safe_name}"},
                                {"name": "SSM_ROLE", "value": config["ssm_role"]},
                            ],
                            "resources": {
                                "requests": {"cpu": "50m", "memory": "128Mi"},
                                "limits": {"cpu": "200m", "memory": "256Mi"},
                            },
                        }
                    ],
                },
            },
        },
    }

    path = f"/apis/batch/v1/namespaces/{config['namespace']}/jobs"

    # Delete existing job first if any
    del_status, _ = k8s_request(
        "DELETE",
        f"{path}/{job_name}?propagationPolicy=Background",
        config["cluster"],
        config["region"],
    )

    if del_status in (200, 202):
        import time
        time.sleep(5)

    status, resp = k8s_request("POST", path, config["cluster"], config["region"], job)

    if status in (200, 201):
        return {"status": "created", "job": job_name, "instance_name": f"ssm-{safe_name}"}
    elif status == 409:
        return {"status": "exists", "job": job_name, "instance_name": f"ssm-{safe_name}"}
    else:
        raise Exception(f"Failed to create job: {status} {resp}")


def delete_pod(username, config):
    """Delete a developer's SSM agent Job."""
    safe_name = re.sub(r"[^a-z0-9-]", "-", username.lower())[:50]
    job_name = f"ssm-{safe_name}"
    path = f"/apis/batch/v1/namespaces/{config['namespace']}/jobs/{job_name}?propagationPolicy=Background"

    status, resp = k8s_request("DELETE", path, config["cluster"], config["region"])

    # Also deregister from SSM
    ssm = boto3.client("ssm", region_name=config["region"])
    try:
        instances = ssm.describe_instance_information(
            Filters=[{"Key": "ResourceType", "Values": ["ManagedInstance"]}]
        )["InstanceInformationList"]
        for inst in instances:
            if inst.get("Name", "").startswith(f"ssm-{safe_name}"):
                ssm.deregister_managed_instance(InstanceId=inst["InstanceId"])
    except Exception:
        pass

    return {"status": "deleted", "job": job_name}


def handler(event, context):
    config = {
        "cluster": event.get("cluster", "<YOUR_CLUSTER_NAME>"),
        "region": event.get("region", "<AWS_REGION>"),
        "namespace": event.get("namespace", "ssm-agents"),
        "service_account": event.get("service_account", "ssm-pod-manager"),
        "ecr_image": event.get("ecr_image", "<AWS_ACCOUNT_ID>.dkr.ecr.<REGION>.amazonaws.com/ssm-agent:latest"),
        "ssm_role": event.get("ssm_role", "SSMServiceRoleForPods"),
        "session_ttl": int(event.get("session_ttl", 3600)),
    }

    action = event.get("action")
    username = event.get("username")

    if not username:
        return {"statusCode": 400, "body": "username required"}

    if action == "create":
        result = create_pod(username, config)
    elif action == "delete":
        result = delete_pod(username, config)
    else:
        return {"statusCode": 400, "body": "action must be create or delete"}

    return {"statusCode": 200, "body": result}
