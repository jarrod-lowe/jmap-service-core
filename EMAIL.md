# Email System Architecture

## Overview

```mermaid
graph TD
    Sender((Email Sender))
    Webmail((Webmail Client))
    GmailAPI((Gmail API))

    subgraph SM["ses-mail"]
        SES["SES"] --> S3Email["S3"] --> SNS["SNS"] --> Router["router_enrichment"]
        Router --- DDBRoutes[("DynamoDB: Routing")]
        Router --> EB["EventBridge"]
        EB --> JMAPDel["jmap_deliverer"]
        EB --> GmailFwd["gmail_forwarder"]
        EB --> Bouncer["bouncer"]
    end

    subgraph JSC["jmap-service-core"]
        APIGW["API Gateway: Cognito + IAM"] --> JmapAPI["jmap-api"]
        JmapAPI --- PluginReg[("DynamoDB: Plugins + Core Data")]
        BlobUp["blob-upload"] --- S3Blobs["S3 Blobs"]
        BlobDown["blob-download"] --> CF["CloudFront"] --> S3Blobs
        BlobClean["blob-cleanup"] --- S3Blobs
    end

    subgraph JSE["jmap-service-email"]
        Methods["JMAP Methods: Email, Mailbox, Thread"]
        Workers["Workers: index, snippet, cleanup"]
        Methods --- DDBEmail[("DynamoDB: Email Data")]
        Workers --- S3Vec["S3 Vectors + Bedrock"]
    end

    Sender --> SES
    Webmail --> APIGW
    GmailFwd --> GmailAPI
    JMAPDel -- "IAM SigV4" --> APIGW
    JmapAPI -- "Lambda Invoke" --> Methods
    Methods -- "SigV4" --> BlobUp
    Methods -- "SigV4" --> BlobDown

    style SM fill:#e1f5fe,stroke:#0288d1,stroke-width:2px
    style JSC fill:#e8f5e9,stroke:#388e3c,stroke-width:2px
    style JSE fill:#fff3e0,stroke:#f57c00,stroke-width:2px
```

---

## Receive and Import Email

The complete flow from SMTP receipt to search indexing. SES stores the email and notifies via SNS. The router performs a hierarchical DynamoDB lookup and publishes an enriched event to EventBridge. The `jmap_deliverer` handler streams the email, calls core's API to allocate a blob and upload it, then calls Email/import. Core dispatches to the `email-import` plugin Lambda, which downloads the email blob back through core's API (re-entry), parses it, resolves threading, writes all records to DynamoDB, and triggers search indexing.

```mermaid
sequenceDiagram
    participant Sender
    participant SES as ses-mail: SES
    participant S3 as ses-mail: S3
    participant Router as ses-mail: router
    participant EB as ses-mail: EventBridge
    participant Del as ses-mail: jmap_deliverer
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant BlobS3 as core: S3 Blobs
    participant Import as email: email-import
    participant CF as core: CloudFront
    participant EmailDDB as email: DynamoDB
    participant IdxSQS as email: SQS search_index

    rect rgb(225, 245, 254)
        Note over Sender, EB: ses-mail — receive and route
        Sender->>SES: Send email via SMTP
        SES->>S3: Store raw email
        SES->>Router: Trigger via SNS
        Note over Router: DynamoDB routing lookup: exact, normalized, *@domain, global
        Router->>EB: Enriched event with routing actions
        EB->>Del: Via SQS (deliver-to-jmap)
        Del->>S3: Stream email content
    end

    rect rgb(232, 245, 233)
        Note over Del, JAPI: core — Blob/allocate
        Del->>APIGW: POST /jmap-iam Blob/allocate (IAM SigV4)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Generate presigned S3 PUT URL
        Note over JAPI: DynamoDB: pending BLOB# record + quota check
        JAPI-->>APIGW: Presigned URL + blobId
        APIGW-->>Del: Presigned URL + blobId
    end

    rect rgb(225, 245, 254)
        Note over Del, BlobS3: ses-mail — upload blob
        Del->>BlobS3: PUT email to presigned URL
    end

    rect rgb(232, 245, 233)
        Note over Del, JAPI: core — dispatch Email/import
        Del->>APIGW: POST /jmap-iam Email/import (IAM SigV4)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Email/import method target
    end

    rect rgb(255, 243, 224)
        Note over Import: email — receive invocation
        JAPI->>Import: Lambda Invoke (PluginInvocationRequest)
    end

    rect rgb(232, 245, 233)
        Note over Import, BlobS3: core — blob-download (re-entry from email plugin)
        Import->>APIGW: GET /download-iam/{id}/{blobId} (SigV4)
        APIGW->>APIGW: Route to blob-download Lambda
        Note over APIGW: DynamoDB: verify ownership, not deleted
        APIGW->>CF: Generate signed URL (5 min TTL)
        APIGW-->>Import: 302 redirect
        Import->>CF: Follow redirect
        CF->>BlobS3: Serve blob content
        CF-->>Import: Raw email bytes
    end

    rect rgb(255, 243, 224)
        Note over Import, IdxSQS: email — parse and store
        Note over Import: Parse RFC5322 headers + body structure
        Import->>EmailDDB: Thread lookup (MSGID# via LSI2)
        Import->>EmailDDB: TransactWrite
        Note over EmailDDB: EMAIL# + MBOX# membership + THREAD# + CHANGE# + TOK# tokens
        Import->>IdxSQS: Publish for search indexing
        Import-->>JAPI: PluginInvocationResponse
    end

    rect rgb(232, 245, 233)
        Note over JAPI, APIGW: core — return result
        JAPI-->>APIGW: Import result
        APIGW-->>Del: Import result
    end

    rect rgb(225, 245, 254)
        Note over Del, S3: ses-mail — cleanup
        Del->>S3: Delete original email from ses-mail bucket
    end
```

## Forward Email to Gmail

The ses-mail pipeline routes to `gmail_forwarder` when the routing action is forward-to-gmail. It retrieves the OAuth token from SSM, fetches the raw email from S3, and imports it via the Gmail API. On authentication failure, the message is moved to a retry queue. A Step Function monitors token expiry every 5 minutes.

```mermaid
sequenceDiagram
    participant Sender
    participant SES as ses-mail: SES
    participant S3 as ses-mail: S3
    participant Router as ses-mail: router
    participant EB as ses-mail: EventBridge
    participant Fwd as ses-mail: gmail_forwarder
    participant SSM as ses-mail: SSM
    participant Gmail as Gmail API
    participant RetryQ as ses-mail: SQS retry
    participant SF as ses-mail: Step Functions
    participant CW as CloudWatch

    rect rgb(225, 245, 254)
        Note over Sender, EB: ses-mail — receive and route
        Sender->>SES: Send email via SMTP
        SES->>S3: Store raw email
        SES->>Router: Trigger via SNS
        Note over Router: DynamoDB routing lookup
        Router->>EB: Enriched event (action: forward-to-gmail)
        EB->>Fwd: Via SQS (gmail-forwarder)
    end

    rect rgb(225, 245, 254)
        Note over Fwd, Gmail: ses-mail — forward via Gmail API
        Fwd->>SSM: Get OAuth refresh token
        Fwd->>S3: Fetch raw email
        Fwd->>Gmail: Import email (OAuth 2.0)
        alt Success
            Gmail-->>Fwd: OK
            Fwd->>S3: Delete email
        else Token expired
            Gmail-->>Fwd: 401 Unauthorized
            Fwd->>RetryQ: Queue for retry after token refresh
        end
    end

    rect rgb(225, 245, 254)
        Note over SF, CW: ses-mail — token monitoring (every 5 min)
        SF->>SSM: Check Gmail OAuth token expiry
        SF->>CW: Publish TokenSecondsUntilExpiration metric
    end
```

## Bounce Email

When the routing action is bounce, the `bouncer` Lambda generates a bounce message via SES. Different messages are used for authentication failures vs policy violations.

```mermaid
sequenceDiagram
    participant Sender
    participant SES as ses-mail: SES
    participant S3 as ses-mail: S3
    participant Router as ses-mail: router
    participant EB as ses-mail: EventBridge
    participant Bouncer as ses-mail: bouncer

    rect rgb(225, 245, 254)
        Note over Sender, EB: ses-mail — receive and route
        Sender->>SES: Send email via SMTP
        SES->>S3: Store raw email
        SES->>Router: Trigger via SNS
        Note over Router: DynamoDB routing lookup
        Note over Router: Spam/virus/DMARC/auth-fail check
        Router->>EB: Enriched event (action: bounce)
        EB->>Bouncer: Via SQS (bouncer)
    end

    rect rgb(225, 245, 254)
        Note over Bouncer: Generate bounce message
        Bouncer->>SES: Send bounce notification
        Note over Bouncer: Different message for auth-fail vs policy violation
    end
```

## Read Email

A webmail client authenticates via Cognito, then calls Email/get through core's API Gateway. Core dispatches to the `email-get` plugin Lambda, which queries DynamoDB for email metadata. When body content is requested, `email-get` calls back through core's API Gateway to `blob-download`, which returns a CloudFront signed URL redirect. The Lambda follows the redirect to fetch the actual blob content from S3.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant Cognito
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant Get as email: email-get
    participant EmailDDB as email: DynamoDB
    participant BlobDL as core: blob-download
    participant CF as core: CloudFront
    participant S3 as core: S3 Blobs

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — authenticate and dispatch
        User->>Cognito: Authenticate
        Cognito-->>User: JWT token
        User->>APIGW: POST /jmap Email/get (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Extract accountId from JWT sub claim
        Note over JAPI: Plugin Registry: lookup Email/get method target
    end

    rect rgb(255, 243, 224)
        Note over Get, EmailDDB: email — fetch metadata
        JAPI->>Get: Lambda Invoke (PluginInvocationRequest)
        Get->>EmailDDB: BatchGetItem EMAIL# records
        EmailDDB-->>Get: Email metadata (headers, keywords, mailboxIds, size)
    end

    alt Body properties requested (textBody, htmlBody, bodyValues)
        rect rgb(232, 245, 233)
            Note over Get, S3: core — blob-download (re-entry from email plugin)
            Get->>APIGW: GET /download-iam/{id}/{blobId} (SigV4)
            APIGW->>BlobDL: Route to blob-download Lambda
            Note over BlobDL: DynamoDB: verify ownership, not deleted
            BlobDL->>CF: Generate signed URL (5 min TTL)
            BlobDL-->>APIGW: 302 redirect
            APIGW-->>Get: 302 redirect to CloudFront
            Get->>CF: Follow redirect
            CF->>S3: Serve blob (supports range requests for partial bodies)
            CF-->>Get: Body content
        end
        rect rgb(255, 243, 224)
            Note over Get: Extract requested body parts from raw blob
        end
    end

    rect rgb(255, 243, 224)
        Get-->>JAPI: PluginInvocationResponse
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Email data with requested properties
    end
```

## Search Email

The client sends an Email/query request through core's API Gateway. Core dispatches to `email-query` which analyzes the filter operators and routes to one of three search paths: text/subject filters use vector similarity search (Bedrock embeddings stored in S3 Vectors), from/to/cc filters use DynamoDB TOK# address tokens, and mailbox/date filters query DynamoDB MBOX# records via LSI1. Results are merged, sorted, and paginated. A follow-up SearchSnippet/get call retrieves highlighted matching text.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant Query as email: email-query
    participant EmailDDB as email: DynamoDB
    participant BR as email: Bedrock
    participant Vec as email: S3 Vectors
    participant Snip as email: snippet Lambda

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — authenticate and dispatch
        User->>APIGW: POST /jmap Email/query (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Email/query method target
    end

    rect rgb(255, 243, 224)
        Note over Query, Vec: email — execute search
        JAPI->>Query: Lambda Invoke
        Query->>Query: Analyze filter operators
        alt Text or subject filter
            Query->>BR: Generate embedding for search terms
            BR-->>Query: Embedding vector
            Query->>Vec: Vector similarity search
            Vec-->>Query: Matching email IDs (scored)
        else From, to, or cc filter
            Query->>EmailDDB: Query TOK# address tokens
            EmailDDB-->>Query: Email IDs matching address
        else Mailbox or date filter
            Query->>EmailDDB: Query MBOX# via LSI1 (sorted by receivedAt)
            EmailDDB-->>Query: Email IDs in mailbox
        end
        Query->>Query: Merge results, sort, apply limit
        Query-->>JAPI: Query result (ids, total, state)
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Search results (email IDs)
    end

    rect rgb(232, 245, 233)
        Note over User, Snip: core — dispatch SearchSnippet/get
        User->>APIGW: POST /jmap SearchSnippet/get (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup SearchSnippet/get method target
    end

    rect rgb(255, 243, 224)
        Note over Snip: email — generate highlighted snippets
        JAPI->>Snip: Lambda Invoke
        Snip->>EmailDDB: Get email text content
        Snip->>Snip: Highlight matching search terms
        Snip-->>JAPI: Snippets with highlighted text
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Highlighted search snippets
    end
```

## Compose Email

The client allocates a blob through core's API (presigned S3 URL with quota check), uploads the email content directly to S3, then calls Email/set create through core's API Gateway. Core dispatches to `email-set` which validates and writes the email record, mailbox membership, and change log to DynamoDB in a transaction, then triggers search indexing.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant BlobS3 as core: S3 Blobs
    participant CoreDDB as core: DynamoDB
    participant Set as email: email-set
    participant EmailDDB as email: DynamoDB
    participant IdxSQS as email: SQS search_index

    rect rgb(232, 245, 233)
        Note over User, CoreDDB: core — Blob/allocate
        User->>APIGW: POST /jmap Blob/allocate (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Validate type, size, capabilities
        JAPI->>BlobS3: Generate presigned PUT URL
        JAPI->>CoreDDB: TransactWrite (pending BLOB# + quota deduction)
        JAPI-->>APIGW: Presigned URL + blobId
        APIGW-->>User: Presigned URL + blobId
    end

    User->>BlobS3: PUT email content to presigned URL

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — dispatch Email/set
        User->>APIGW: POST /jmap Email/set create (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Email/set method target
    end

    rect rgb(255, 243, 224)
        Note over Set, IdxSQS: email — create email record
        JAPI->>Set: Lambda Invoke
        Note over Set: Validate email properties
        Set->>EmailDDB: TransactWrite
        Note over EmailDDB: EMAIL# + MBOX# membership + CHANGE# entry
        Set->>IdxSQS: Publish for search indexing
        Set-->>JAPI: PluginInvocationResponse (created map)
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Email created (id, state)
    end
```

## Manage Email

Update operations modify keywords (read, flagged, etc.) or move emails between mailboxes. Destroy operations soft-delete the email and queue the blob for async cleanup. All operations go through core's API Gateway and are dispatched to `email-set`.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant Set as email: email-set
    participant EmailDDB as email: DynamoDB
    participant IdxSQS as email: SQS search_index
    participant BlobDelSQS as email: SQS blob_delete
    participant CleanAPIGW as core: API Gateway
    participant Clean as core: blob-cleanup
    participant BlobS3 as core: S3 Blobs

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — authenticate and dispatch
        User->>APIGW: POST /jmap Email/set (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Email/set method target
    end

    alt Update (keywords, flags, mailbox move)
        rect rgb(255, 243, 224)
            Note over Set, IdxSQS: email — update email
            JAPI->>Set: Lambda Invoke
            Set->>EmailDDB: GetItem current email
            Set->>EmailDDB: TransactWrite (updated EMAIL# + MBOX# + CHANGE#)
            Set->>IdxSQS: Publish for re-indexing
            Set-->>JAPI: Updated map
        end
    else Destroy
        rect rgb(255, 243, 224)
            Note over Set, BlobDelSQS: email — soft delete
            JAPI->>Set: Lambda Invoke
            Set->>EmailDDB: GetItem current email
            Set->>EmailDDB: TransactWrite (soft delete EMAIL# + remove MBOX# + CHANGE#)
            Set->>BlobDelSQS: Queue blob ID for async deletion
            Set-->>JAPI: Destroyed map
        end
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Result
    end

    Note over BlobDelSQS, BlobS3: Async blob cleanup chain
    rect rgb(255, 243, 224)
        Note over BlobDelSQS: email — blob-delete Lambda reads SQS
        BlobDelSQS->>CleanAPIGW: DELETE /delete-iam/{id}/{blobId} (SigV4)
    end
    rect rgb(232, 245, 233)
        Note over Clean, BlobS3: core — delete blob
        CleanAPIGW->>Clean: Route to blob-cleanup Lambda
        Clean->>BlobS3: DeleteObject
    end
```

## Track Changes

All JMAP types (Email, Mailbox, Thread) use the same changes pattern. The client sends a `sinceState` token. The changes Lambda queries CHANGE# records from DynamoDB, groups them into created/updated/destroyed lists, and returns them. If too many changes accumulated, it returns `hasMore: true` with a partial state for the client to poll again.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant Changes as email: changes Lambda
    participant EmailDDB as email: DynamoDB

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — authenticate and dispatch
        User->>APIGW: POST /jmap Email/changes (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Email/changes method target
    end

    rect rgb(255, 243, 224)
        Note over Changes, EmailDDB: email — compute changes
        JAPI->>Changes: Lambda Invoke
        Changes->>EmailDDB: Query CHANGE# records since given state
        Changes->>Changes: Group into created, updated, destroyed lists
        alt Changes fit in one response
            Changes-->>JAPI: created[], updated[], destroyed[], newState
        else Too many changes to return at once
            Changes-->>JAPI: created[], updated[], destroyed[], hasMore, upToState
            Note over Changes: Client must poll again with upToState
        end
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Changes
    end
```

## Manage Mailboxes

Mailbox operations go through core's API Gateway and are dispatched to the mailbox Lambdas. Creating a mailbox writes a MAILBOX# record with name and optional role. Destroying validates that it is not the last mailbox and that role constraints are respected. All mutations write a CHANGE# entry for change tracking.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant ML as email: mailbox Lambda
    participant EmailDDB as email: DynamoDB

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — Mailbox/get
        User->>APIGW: POST /jmap Mailbox/get (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Mailbox/get method target
    end

    rect rgb(255, 243, 224)
        JAPI->>ML: Lambda Invoke
        ML->>EmailDDB: Query MAILBOX# records
        ML-->>JAPI: Mailbox list (name, role, unreadCounts, etc.)
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Mailboxes
    end

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — Mailbox/set
        User->>APIGW: POST /jmap Mailbox/set (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Mailbox/set method target
    end

    rect rgb(255, 243, 224)
        JAPI->>ML: Lambda Invoke
        alt Create
            ML->>EmailDDB: Write MAILBOX# + CHANGE#
        else Update (rename, role change)
            ML->>EmailDDB: Update MAILBOX# + CHANGE#
        else Destroy
            ML->>EmailDDB: Validate: not last mailbox, role constraints
            ML->>EmailDDB: Delete MAILBOX# + CHANGE#
        end
        ML-->>JAPI: Result
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Result
    end
```

## View Threads

Thread retrieval queries DynamoDB LSI3 to find all email IDs belonging to a thread. Thread changes use the same CHANGE# pattern as Email and Mailbox.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant TL as email: thread Lambda
    participant EmailDDB as email: DynamoDB

    rect rgb(232, 245, 233)
        Note over User, JAPI: core — authenticate and dispatch
        User->>APIGW: POST /jmap Thread/get (Cognito JWT)
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Plugin Registry: lookup Thread/get method target
    end

    rect rgb(255, 243, 224)
        Note over TL, EmailDDB: email — fetch threads
        JAPI->>TL: Lambda Invoke
        TL->>EmailDDB: Query LSI3 by THREAD# entries
        EmailDDB-->>TL: Email IDs grouped by thread
        TL-->>JAPI: Thread list with emailIds
    end

    rect rgb(232, 245, 233)
        JAPI-->>APIGW: Response
        APIGW-->>User: Threads
    end
```

## Blob Operations

The complete blob lifecycle within core. Blobs can be allocated (presigned URL with quota check), directly uploaded, downloaded (via CloudFront signed URL), confirmed (async via S3 event), and deleted (mark deleted then async S3 cleanup). A scheduled Lambda cleans up expired pending allocations via a GSI query.

```mermaid
sequenceDiagram
    participant Client
    participant APIGW as core: API Gateway
    participant JAPI as core: jmap-api
    participant BlobS3 as core: S3
    participant CoreDDB as core: DynamoDB
    participant CF as core: CloudFront
    participant Confirm as core: blob-confirm
    participant Clean as core: blob-cleanup

    rect rgb(232, 245, 233)
        Note over Client, CoreDDB: Blob/Allocate (presigned upload)
        Client->>APIGW: POST /jmap Blob/allocate
        APIGW->>JAPI: Route to Lambda
        Note over JAPI: Validate type, size, capabilities
        JAPI->>BlobS3: Generate presigned PUT URL
        JAPI->>CoreDDB: TransactWrite (pending BLOB# + quota deduction)
        JAPI-->>APIGW: Presigned URL + blobId
        APIGW-->>Client: Presigned URL + blobId
        Client->>BlobS3: PUT to presigned URL
    end

    rect rgb(232, 245, 233)
        Note over Client, CoreDDB: Blob/Upload (direct)
        Client->>APIGW: POST /upload/{accountId}
        APIGW->>JAPI: Route to blob-upload Lambda
        JAPI->>BlobS3: PutObject (tagged confirmed)
        JAPI->>CoreDDB: Create confirmed BLOB# record
        JAPI-->>APIGW: blobId, type, size
        APIGW-->>Client: Upload result
    end

    rect rgb(232, 245, 233)
        Note over Client, CF: Blob/Download
        Client->>APIGW: GET /download/{accountId}/{blobId}
        APIGW->>JAPI: Route to blob-download Lambda
        Note over JAPI: DynamoDB: verify ownership, not deleted
        JAPI->>CF: Generate signed URL (5 min TTL)
        JAPI-->>APIGW: 302 redirect
        APIGW-->>Client: 302 redirect to CloudFront
        Client->>CF: Follow redirect
        CF->>BlobS3: Serve blob content
    end

    rect rgb(232, 245, 233)
        Note over Confirm, CoreDDB: Blob Confirm (async, triggered by S3 event)
        BlobS3->>Confirm: ObjectCreated event
        Confirm->>CoreDDB: Update BLOB# status to confirmed
        Confirm->>CoreDDB: Update META# quota (confirm deduction)
    end

    rect rgb(232, 245, 233)
        Note over Clean, BlobS3: Blob Delete (async via SQS)
        APIGW->>CoreDDB: Mark BLOB# deletedAt
        SQS->>Clean: Trigger blob-cleanup Lambda
        Clean->>BlobS3: DeleteObject
        Clean->>CoreDDB: Remove BLOB# record
    end
```

## Account Setup

When a user first logs in via Cognito, the post-authentication trigger invokes `account-init` which creates a META# record in DynamoDB with quota settings, publishes an `account.created` event to plugin SQS queues (so jmap-service-email can create default mailboxes like Inbox, Sent, Drafts), and sets a Cognito attribute to prevent re-initialization. The client then calls `/.well-known/jmap` to get the JMAP session with capabilities and API URLs.

```mermaid
sequenceDiagram
    participant User as Webmail
    participant Cognito
    participant Init as core: account-init
    participant CoreDDB as core: DynamoDB
    participant PluginSQS as email: SQS account_events
    participant EmailInit as email: account handler
    participant EmailDDB as email: DynamoDB
    participant Session as core: get-jmap-session
    participant APIGW as core: API Gateway
    participant Reg as core: Plugin Registry

    rect rgb(232, 245, 233)
        Note over User, CoreDDB: core — first login
        User->>Cognito: Authenticate
        Cognito->>Init: Post-authentication trigger
        Init->>CoreDDB: Create META# record
        Note over CoreDDB: quotaBytes, quotaRemaining, accountType
        Init->>PluginSQS: Publish account.created event
        Init->>Cognito: Set account_initialized = true
    end

    rect rgb(255, 243, 224)
        Note over EmailInit, EmailDDB: email — create default mailboxes
        PluginSQS->>EmailInit: Consume account.created event
        EmailInit->>EmailDDB: Create Inbox, Sent, Drafts, Trash, Spam, Archive mailboxes
    end

    rect rgb(232, 245, 233)
        Note over User, Reg: core — session discovery
        User->>APIGW: GET /.well-known/jmap (Cognito JWT)
        APIGW->>Session: Route to Lambda
        Session->>CoreDDB: EnsureAccount (idempotent update)
        Session->>Reg: Load all plugin capabilities
        Session-->>APIGW: JMAP session
        APIGW-->>User: Session (apiUrl, downloadUrl, uploadUrl, capabilities, accountId)
    end
```

## Background: Search Indexing

When an email is created or updated, the `email-index` Lambda processes it from the search_index SQS queue. It extracts from/to/cc addresses and writes TOK# token records to DynamoDB for address-based search. It generates an embedding vector via Bedrock and upserts it into S3 Vectors for semantic search. It also generates an AI summary via Bedrock and stores it on the email record.

```mermaid
sequenceDiagram
    participant IdxSQS as email: SQS search_index
    participant Index as email: email-index
    participant EmailDDB as email: DynamoDB
    participant BR as email: Bedrock
    participant Vec as email: S3 Vectors

    rect rgb(255, 243, 224)
        Note over IdxSQS, Vec: email — background indexing pipeline
        IdxSQS->>Index: Email created/updated event
        Index->>EmailDDB: GetItem EMAIL# record
        Index->>Index: Extract from, to, cc addresses
        Index->>EmailDDB: Write TOK# address tokens
        Index->>BR: Generate embedding (subject + body text)
        BR-->>Index: Embedding vector
        Index->>Vec: Upsert vector (emailId mapped to embedding)
        Index->>BR: Generate AI summary of email content
        BR-->>Index: Summary text
        Index->>EmailDDB: Update EMAIL# with summary
        Index-->>IdxSQS: Acknowledge and delete message
    end
```

## Background: Operational Tasks

**Canary monitoring**: A Step Function runs hourly. `canary_sender` validates DNS records (MX, SPF, DMARC, MTA-STS), sends a test email via SES, and writes a tracking record to DynamoDB. After a 90-second wait, `canary_monitor` checks whether the email was received through the pipeline and publishes processing time and success metrics to CloudWatch.

**Token monitoring**: A Step Function runs every 5 minutes, reads the Gmail OAuth token expiry from SSM, and publishes a `TokenSecondsUntilExpiration` metric to CloudWatch.

**SMTP credential management**: DynamoDB Streams triggers `smtp_credential_manager` on SMTP_USER# record changes. For new users it creates an IAM user, generates an SES SMTP password, encrypts it with KMS, and stores it. For deleted users it removes the IAM user and credentials.

```mermaid
sequenceDiagram
    participant SF as ses-mail: Step Functions
    participant Canary as ses-mail: canary_sender
    participant DNS
    participant SES as ses-mail: SES
    participant DDB as ses-mail: DynamoDB
    participant Monitor as ses-mail: canary_monitor
    participant CW as CloudWatch
    participant TM as ses-mail: token-monitor
    participant SSM as ses-mail: SSM
    participant SCM as ses-mail: smtp_credential_manager
    participant IAM
    participant KMS

    rect rgb(225, 245, 254)
        Note over SF, CW: ses-mail — Canary Monitoring (hourly)
        SF->>Canary: Trigger
        Canary->>DNS: Validate MX, SPF, DMARC, MTA-STS records
        Canary->>SES: Send test email
        Canary->>DDB: Write CANARY# tracking record
        SF->>SF: Wait 90 seconds
        SF->>Monitor: Trigger
        Monitor->>DDB: Check CANARY# record (was email received?)
        Monitor->>CW: Publish processing time + success/failure metrics
    end

    rect rgb(225, 245, 254)
        Note over SF, CW: ses-mail — Token Monitoring (every 5 min)
        SF->>TM: Trigger
        TM->>SSM: Check Gmail OAuth token expiry
        TM->>CW: Publish TokenSecondsUntilExpiration metric
    end

    rect rgb(225, 245, 254)
        Note over SCM, KMS: ses-mail — SMTP Credential Management
        participant Stream as ses-mail: DynamoDB Streams
        Stream->>SCM: SMTP_USER# record change
        alt New SMTP user
            SCM->>IAM: Create IAM user
            SCM->>SCM: Generate SES SMTP password
            SCM->>KMS: Encrypt password
            SCM->>DDB: Store encrypted credentials
        else Deleted SMTP user
            SCM->>IAM: Delete IAM user
            SCM->>DDB: Remove credentials
        end
    end
```
