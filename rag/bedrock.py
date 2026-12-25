"""Amazon Bedrock: Titan embeddings and a chat model through the Converse API.

Credentials come from the default AWS chain: on the k3s node that is the
instance IAM role (no keys in the cluster).
"""
import json

import boto3
from botocore.config import Config

EMBED_DIMENSIONS = 512
MAX_EMBED_CHARS = 20000


class Bedrock:
    def __init__(self, region, model_id, embed_model_id, max_tokens=800):
        self.model_id = model_id
        self.embed_model_id = embed_model_id
        self.max_tokens = max_tokens
        self._client = boto3.client(
            "bedrock-runtime",
            region_name=region,
            config=Config(retries={"max_attempts": 5, "mode": "adaptive"}, read_timeout=60),
        )

    def embed(self, text):
        """Unit-length vector, so a dot product is the cosine similarity."""
        body = {"inputText": text[:MAX_EMBED_CHARS], "dimensions": EMBED_DIMENSIONS, "normalize": True}
        response = self._client.invoke_model(
            modelId=self.embed_model_id,
            body=json.dumps(body),
            contentType="application/json",
            accept="application/json",
        )
        return json.loads(response["body"].read())["embedding"]

    def generate(self, system, prompt):
        response = self._client.converse(
            modelId=self.model_id,
            system=[{"text": system}],
            messages=[{"role": "user", "content": [{"text": prompt}]}],
            # maxTokens is set on purpose: unset, Bedrock reserves the model maximum.
            inferenceConfig={"maxTokens": self.max_tokens, "temperature": 0.2},
        )
        blocks = response["output"]["message"]["content"]
        return "".join(block.get("text", "") for block in blocks).strip()
