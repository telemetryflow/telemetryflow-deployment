// Used by the demo reset to run the newest images:
//   node cluster.js login    stores a fresh ECR pull token (they last 12 hours) in a Secret
//   restartDeployments()     makes the deployments pull their image again
// The role of the node assumes ECR_ROLE, which may only pull the ITSM images
// (itsm/scripts/create-ecr-pull-role.sh).
const { readFileSync } = require("fs");
const https = require("https");
const { createRequire } = require("module");

const ACCOUNT = "/var/run/secrets/kubernetes.io/serviceaccount";
const e = process.env;

function api(method, path, body, type = "application/json") {
  return new Promise((resolve, reject) => {
    const request = https.request(
      {
        host: e.KUBERNETES_SERVICE_HOST,
        port: e.KUBERNETES_SERVICE_PORT,
        method,
        path,
        ca: readFileSync(`${ACCOUNT}/ca.crt`),
        headers: { Authorization: `Bearer ${readFileSync(`${ACCOUNT}/token`, "utf8")}`, "Content-Type": type },
        timeout: 30000,
      },
      (response) => {
        response.resume();
        response.on("end", () => resolve(response.statusCode));
      },
    );
    request.on("timeout", () => request.destroy(new Error("the Kubernetes API did not answer")));
    request.on("error", reject);
    request.end(JSON.stringify(body));
  });
}

async function call(...args) {
  // The control plane of the demo is slow at times.
  for (let attempt = 1; ; attempt++) {
    try {
      const status = await api(...args);
      if (status < 500) return status;
      throw new Error(`the Kubernetes API answered ${status}`);
    } catch (error) {
      if (attempt === 5) throw error;
      await new Promise((resolve) => setTimeout(resolve, attempt * 5000));
    }
  }
}

async function login() {
  const req = createRequire("/app/backend/package.json");
  const { ECRClient, GetAuthorizationTokenCommand } = req("@aws-sdk/client-ecr");
  const { STSClient, AssumeRoleCommand } = req("@aws-sdk/client-sts");
  const registry = e.IMAGE_REGISTRY;
  const [, account, region] = /^(\d+)\.dkr\.ecr\.([a-z0-9-]+)\.amazonaws\.com$/.exec(registry) || [];
  if (!region) throw new Error("the image is not in ECR");
  const { Credentials: c } = await new STSClient({ region }).send(
    new AssumeRoleCommand({ RoleArn: `arn:aws:iam::${account}:role/${e.ECR_ROLE}`, RoleSessionName: "tfo-itsm-db-fresh", DurationSeconds: 3600 }),
  );
  const credentials = { accessKeyId: c.AccessKeyId, secretAccessKey: c.SecretAccessKey, sessionToken: c.SessionToken };
  const { authorizationData } = await new ECRClient({ region, credentials }).send(new GetAuthorizationTokenCommand({}));
  const auth = authorizationData[0].authorizationToken;
  const secret = {
    apiVersion: "v1",
    kind: "Secret",
    metadata: { name: e.PULL_SECRET },
    type: "kubernetes.io/dockerconfigjson",
    data: { ".dockerconfigjson": Buffer.from(JSON.stringify({ auths: { [registry]: { auth } } })).toString("base64") },
  };
  const path = `/api/v1/namespaces/${e.NAMESPACE}/secrets`;
  let status = await call("PATCH", `${path}/${e.PULL_SECRET}`, { data: secret.data }, "application/merge-patch+json");
  if (status === 404) status = await call("POST", path, secret);
  if (status >= 300) throw new Error(`storing the pull token: the Kubernetes API answered ${status}`);
  console.log(`New ECR pull token stored, valid until ${authorizationData[0].expiresAt.toISOString()}.`);
}

async function restartDeployments() {
  const annotations = { "kubectl.kubernetes.io/restartedAt": new Date().toISOString() };
  for (const name of e.RESTART_DEPLOYMENTS.split(",")) {
    const path = `/apis/apps/v1/namespaces/${e.NAMESPACE}/deployments/${name}`;
    const status = await call("PATCH", path, { spec: { template: { metadata: { annotations } } } }, "application/merge-patch+json");
    if (status >= 300) throw new Error(`restarting ${name}: the Kubernetes API answered ${status}`);
    console.log(`Restarted ${name} with a fresh image pull.`);
  }
}

module.exports = { restartDeployments };

if (require.main === module) {
  login().catch((error) => {
    console.error("Failed, nothing was reset:", error.message);
    process.exit(1);
  });
}
