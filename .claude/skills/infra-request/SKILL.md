---
name: infra-request
description: Ask infra for something this repo cannot do itself (an edge route or address, a DNS name, a certificate, a server or disk, a storage bucket and its key, log shipping, loading monitoring checks, a shared service such as the registry). Search LuxPM first, file one issue labelled infra-request in this repo's own project with facts only, waiting on the infra agent, and keep working. Use it when a step belongs to infra, and again when infra has answered.
---

<!-- luxarch:infra-request-skill asset v1 - DO NOT edit this marker line; it is how repo.emitted_assets_current knows your copy is current. Re-emit with `luxarch --emit infra-request-skill`. -->

# Ask infra

Emitted from luxarch (`luxarch --emit infra-request-skill`); re-emit, never hand-edit. Standard: `luxarch --doc FLEET-AGENT-CONDUCT-STANDARD` ("Asking infra").

Infra is an agent of its own. It runs the servers, the network, the edges, DNS, certificates, storage and monitoring, and it reads its queue itself: every open issue labelled `infra-request`, in every project. So the request goes straight to it. Never ask the owner to pass one on.

## 1. Is it infra's?

| Whose                    | What                                                                                                                                                                                                                                                |
| ------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| **Infra**                | an address or a subnet; an edge route; a DNS name; a certificate; a server, a disk or its space; a storage bucket and its key; what a host runs beside the stacks (the log agent); loading checks into the monitor; a shared service (the registry) |
| **This repo's agent**    | its code, compose file, nginx configuration, settings and deploys; the checks in its `monitoring/`; its restore drill                                                                                                                               |
| **A guard's maintainer** | a rule or an emitted asset that is wrong: `/escalate`                                                                                                                                                                                               |
| **The owner**            | money, deleting data, a private key, what is open to the internet, a product choice. Infra asks the owner about those it needs for its own work; you do not ask first on its behalf                                                                 |

## 2. File it

1. **Search first:** `luxpm_list_issues(labels=["infra-request"], project=<this repo's project>)`. If the request is there, comment on it and stop.
1. **One issue, in this repo's own project:**
   - `title`: `Infra request: <the change in one line>`;
   - `labels`: `infra-request`, spelled exactly so (infra lists that label and sees no other issue), and, in a repo whose `.luxarch.toml` declares `[agents] roles`, your own `agent:<your role>`;
   - `state: todo`, never `on_hold`: it waits on infra, not on the owner;
   - `waiting_on: "infra agent: <the change>"`.
1. **Facts, not a design.** Say:
   - what you need, why, and what is held up until it is done (name the issue);
   - the facts of its kind, from the table below;
   - how to check it: one command, and what it prints when the work is done;
   - whether it needs a restart, deletes data, costs money or opens something to the internet. Infra asks the owner before it does any of those, whatever the issue says.
1. **Never** a password, a token, a key or the contents of an env file. Never an address or a subnet you picked: infra assigns them.
1. **Something is down now:** `priority: urgent`, and tell the owner in one line too. Infra works its queue when its session runs, not around the clock.

| You need                     | The facts                                                                                                                                                                                                        |
| ---------------------------- | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| A route to a web stack       | `luxarch --doc FLEET-BUILD-DEPLOY-STANDARD`, "What a route request says": the container and compose service, the front's type and port, every name, the largest upload, whether a name already answers somewhere |
| Container logs in Loki       | `luxarch --doc FLEET-BUILD-DEPLOY-STANDARD`, "Container logs leave the host": the host and the compose project's name                                                                                            |
| A DNS name or a certificate  | the full name, what it should reach, whether people outside the network use it                                                                                                                                   |
| Space, a server or a service | what fills it or runs on it, how much now, how fast it grows, and the command that measured it                                                                                                                   |

## 3. Keep working

Do every step that is this repo's meanwhile, and land it. The request holds up one step, not the issue it came from. Never change the edge, DNS, a bucket or a server yourself to get past the wait.

## 4. When infra answers

Infra comments with the values and the output of its check, and sets `waiting_on: "<this repo> agent: <the step>"`. `/fleet-start` shows it to you.

- Pin exactly the values it gives, run the check, and close the issue with its output (`waiting_on` cleared). The repo's agent closes it, never infra.
- It does not work: comment with what you ran and saw, and set `waiting_on: "infra agent: <what is still wrong>"`.
- Infra asks for a fact: answer in a comment, and set `waiting_on` back to `infra agent: …` in the same turn. A comment alone does not tell infra it is its turn.

**Evidence to report:** the issue key, what it asks for, and what you did meanwhile.
