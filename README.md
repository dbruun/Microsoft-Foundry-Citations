# Foundry agent citations for documents in Blob Storage

This example uses an **existing Microsoft Foundry account and project**, model deployment, storage account and blob container. Bicep deploys a new Azure AI Search service and grants its managed identity read access to that storage account. A blob indexer extracts text and source metadata into a search index; a Foundry prompt agent searches it and returns citation annotations. No blobs or Foundry resources are created or modified.

The example uses one search document per blob, keyword search and the original blob URL. It does not create embeddings, chunk documents, extract scanned text with OCR, or provide page-level citations. Azure resources incur charges, including the Basic search service and model usage.

## Prerequisites

- Azure CLI signed in with `az login`, Bicep (`az bicep`), and Bash. These examples target Azure public cloud and a single subscription; the storage account may be in a different resource group.
- An existing Foundry project with a deployed model that supports agents, and a container containing supported text-bearing documents such as PDF or DOCX. See [supported formats and blob indexer limits](https://learn.microsoft.com/azure/search/search-how-to-index-azure-blob-storage).
- Permission to deploy resources and create role assignments on the search service and storage account. Enable the Foundry **account's** system-assigned identity and copy its principal (object) ID. Role assignments can take several minutes to propagate.
- Network access from the CLI and Foundry to Search and from Search to Blob Storage. This sample enables the public Search endpoint; it does not configure private endpoints, storage firewall exceptions, or private DNS. Configure [trusted-service or private networking](https://learn.microsoft.com/azure/search/search-indexer-howto-access-trusted-service-exception) as appropriate before indexing restricted storage.

## 1. Deploy Search

Run from the repository root, replacing the values. The storage account must already exist in the selected subscription. Choose a unique, valid Search service name and a supported region.

```bash
SUBSCRIPTION_ID="<subscription-id>"
RESOURCE_GROUP="<resource-group-for-search>"
LOCATION="<azure-region>"
SEARCH_NAME="<globally-unique-search-name>"
STORAGE_RG="<existing-storage-resource-group>"
STORAGE_NAME="<existing-storage-account>"
CONTAINER="<existing-container>"
FOUNDRY_PRINCIPAL_ID="<foundry-account-managed-identity-object-id>"
INDEX="blob-citations"

az account set --subscription "$SUBSCRIPTION_ID"
az deployment group create --resource-group "$RESOURCE_GROUP" \
  --template-file infra/main.bicep \
  --parameters searchName="$SEARCH_NAME" location="$LOCATION" \
    storageAccountName="$STORAGE_NAME" storageResourceGroup="$STORAGE_RG"

SEARCH_ID=$(az search service show -g "$RESOURCE_GROUP" -n "$SEARCH_NAME" --query id -o tsv)
STORAGE_ID=$(az storage account show -g "$STORAGE_RG" -n "$STORAGE_NAME" --query id -o tsv)
SEARCH_ENDPOINT="https://${SEARCH_NAME}.search.windows.net"
```

The template grants **Storage Blob Data Reader** at storage-account scope to the Search identity. Narrow the assignment to a container if required by your security policy. It enables Microsoft Entra authentication and disables Search API keys. For an existing Search service instead, skip the deployment, set `SEARCH_ID`, `STORAGE_ID`, and `SEARCH_ENDPOINT` to the existing resources, enable its system-assigned identity and Entra data-plane access, and grant that identity Storage Blob Data Reader. Do not redeploy this template over an existing service: it specifies service settings.

Grant the Foundry account identity the roles specified by the [Foundry Search tool documentation](https://learn.microsoft.com/azure/foundry/agents/how-to/tools/ai-search). Grant the signed-in operator roles for creating objects and checking data:

```bash
OPERATOR_ID=$(az ad signed-in-user show --query id -o tsv)
for ROLE in "Search Service Contributor" "Search Index Data Contributor"; do
  az role assignment create --assignee-object-id "$FOUNDRY_PRINCIPAL_ID" \
    --assignee-principal-type ServicePrincipal --role "$ROLE" --scope "$SEARCH_ID"
done
for ROLE in "Search Service Contributor" "Search Index Data Reader"; do
  az role assignment create --assignee-object-id "$OPERATOR_ID" \
    --assignee-principal-type User --role "$ROLE" --scope "$SEARCH_ID"
done
```

These Foundry roles include write permissions; review them against your organization's policy. If using a service principal as the operator, substitute its object ID and principal type. Wait for role propagation before continuing.

## 2. Create and run the ingestion pipeline

These commands create a Search index, blob data source and indexer through the Search data-plane REST API. They use Entra authentication and do not require a storage key. They **replace definitions with the same names**: use a new `INDEX` name to avoid overwriting existing resources. The indexer runs on creation and every two hours thereafter.

```bash
API_VERSION="2024-07-01"
az rest --method put --resource https://search.azure.com \
  --url "$SEARCH_ENDPOINT/indexes/$INDEX?api-version=$API_VERSION" \
  --headers "Content-Type=application/json" --body "{
    \"name\":\"$INDEX\",
    \"fields\":[
      {\"name\":\"id\",\"type\":\"Edm.String\",\"key\":true,\"searchable\":false,\"filterable\":true},
      {\"name\":\"content\",\"type\":\"Edm.String\",\"searchable\":true,\"retrievable\":true},
      {\"name\":\"title\",\"type\":\"Edm.String\",\"searchable\":true,\"retrievable\":true},
      {\"name\":\"url\",\"type\":\"Edm.String\",\"searchable\":false,\"retrievable\":true}
    ]
  }"

az rest --method put --resource https://search.azure.com \
  --url "$SEARCH_ENDPOINT/datasources/$INDEX-source?api-version=$API_VERSION" \
  --headers "Content-Type=application/json" --body "{
    \"name\":\"$INDEX-source\",
    \"type\":\"azureblob\",
    \"credentials\":{\"connectionString\":\"ResourceId=$STORAGE_ID;\"},
    \"container\":{\"name\":\"$CONTAINER\"}
  }"

az rest --method put --resource https://search.azure.com \
  --url "$SEARCH_ENDPOINT/indexers/$INDEX-indexer?api-version=$API_VERSION" \
  --headers "Content-Type=application/json" --body "{
    \"name\":\"$INDEX-indexer\",
    \"dataSourceName\":\"$INDEX-source\",
    \"targetIndexName\":\"$INDEX\",
    \"schedule\":{\"interval\":\"PT2H\"},
    \"parameters\":{\"configuration\":{\"dataToExtract\":\"contentAndMetadata\",\"parsingMode\":\"default\"}},
    \"fieldMappings\":[
      {\"sourceFieldName\":\"metadata_storage_path\",\"targetFieldName\":\"id\",\"mappingFunction\":{\"name\":\"base64Encode\"}},
      {\"sourceFieldName\":\"metadata_storage_path\",\"targetFieldName\":\"url\"},
      {\"sourceFieldName\":\"metadata_storage_name\",\"targetFieldName\":\"title\"}
    ]
  }"
```

Check indexing status and inspect a result (use a word present in a document in place of `example`):

```bash
az rest --method get --resource https://search.azure.com \
  --url "$SEARCH_ENDPOINT/indexers/$INDEX-indexer/status?api-version=$API_VERSION"
az rest --method post --resource https://search.azure.com \
  --url "$SEARCH_ENDPOINT/indexes/$INDEX/docs/search?api-version=$API_VERSION" \
  --headers "Content-Type=application/json" \
  --body '{"search":"example","select":"id,title,url,content","top":1}'
```

Wait for a successful indexer run and confirm that `content`, `title` and `url` contain the expected values. Check indexer errors for access, format and size problems. To ingest updates immediately, run `az rest --method post --resource https://search.azure.com --url "$SEARCH_ENDPOINT/indexers/$INDEX-indexer/run?api-version=$API_VERSION"` and check status again. The schedule detects additions and changes; configure an appropriate [deletion detection policy](https://learn.microsoft.com/azure/search/search-howto-index-changed-deleted-blobs) to remove deleted blobs from the index.

## 3. Connect and test the prompt agent

1. In the Foundry project, create a connection to the Search endpoint using the project/account managed identity, following the [Search tool setup](https://learn.microsoft.com/azure/foundry/agents/how-to/tools/ai-search). Use the existing Foundry project and model deployment.
2. Create a **prompt agent** (or edit an existing one). Add the Azure AI Search tool under its knowledge/tools, select the connection and `blob-citations` (or your chosen `INDEX`). Set query type to **simple**: this index has no vectors or semantic configuration. Save the agent.
3. Use instructions such as: “Answer using the search results. Cite the source for each factual claim. If the sources do not contain the answer, say so; do not invent citations.”
4. In the playground, ask a question whose answer appears in an indexed document. Check that the response has a citation with the expected title and blob URL. Follow the citation with an authorized identity. If integrating an application, preserve and render the response's `url_citation` annotations (including title, URL and text offsets); plain response text alone can lose citation metadata. See the linked Foundry documentation for current portal and API examples.

## What the index must capture

| Field | Source | Purpose |
|---|---|---|
| `id` | `metadata_storage_path`, Base64 encoded | Stable, Search-safe key for the blob; **not** the citation link. |
| `content` | Extracted blob text | Searchable and retrievable evidence for the answer. |
| `title` | `metadata_storage_name` | Retrievable human-readable citation title. |
| `url` | Unencoded `metadata_storage_path` | Retrievable canonical blob URI for the citation. |

The [blob indexer](https://learn.microsoft.com/azure/search/search-how-to-index-azure-blob-storage) automatically maps extracted `content`; the explicit mappings preserve both the encoded key and unencoded URL. If your existing pipeline chunks documents, give each chunk a unique key and copy the same source title and URL to **every** chunk. Capture page number or offsets during extraction if needed; a chunk number is not necessarily a page number. Configure your Foundry index field mappings when using different field names; verify the resulting annotations rather than assuming an arbitrary schema maps automatically. Index schema changes may require a new index and reingestion.

**Access and security:** A blob URI is not an authorization grant. Private blob links require the reader to have Blob access and network connectivity; a browser cannot necessarily open a private blob directly. If users cannot access blobs, use an authenticated application/proxy that checks the caller's document permissions before serving the document or issuing a short-lived link. Do not index SAS tokens, account keys, or long-lived signed URLs. Search permissions and the agent's access to the index do not automatically enforce each user's blob ACLs; use an authorized, filtered retrieval design or separate indexes for different audiences. Limit access to the index, agent, and sensitive retrieved content.

## Cleanup

Remove the Search service and the Storage Blob Data Reader role assignment created by the template when no longer needed; deleting the Search resource alone does not remove its role assignment on the storage account. Remove the Foundry/operator role assignments if retaining the Search service. Do not delete the existing storage account, container, Foundry project, or documents.
