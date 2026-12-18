import { Plugin } from "@opencode/plugin"
import { createHash } from "node:crypto"
import { readFile } from "node:fs/promises"
import { homedir } from "node:os"
import { join } from "node:path"

const PROVIDER_ID = "mlx-agent"
const STATE = join(homedir(), "Library", "Application Support", "mlx-workbench")
const REFRESH_MS = 60_000

type Route = { id: string; context?: number; vision: boolean }
type Door = { baseURL: string; apiKey: string; routes: Route[] }

async function frontDoor(): Promise<Door | undefined> {
  const fleet = JSON.parse(await readFile(join(STATE, "endpoint-fleet.json"), "utf8"))
  const door = (Array.isArray(fleet) ? fleet[0] : fleet)?.frontDoor
  const port = door?.port, digest = door?.apiKeySHA256
  if (!Number.isInteger(port) || typeof digest !== "string" || !/^[0-9a-f]{64}$/.test(digest)) return
  const apiKey = (await readFile(join(STATE, "keys", `${digest}.key`), "utf8")).trim()
  if (createHash("sha256").update(apiKey).digest("hex") !== digest) return
  const baseURL = `http://127.0.0.1:${port}/v1`
  const res = await fetch(`${baseURL}/models`, {
    headers: { Authorization: `Bearer ${apiKey}` },
    signal: AbortSignal.timeout(5_000),
  })
  if (!res.ok) return
  const rows: any[] = (await res.json())?.data ?? []
  const routes = rows
    .filter((row) => typeof row?.id === "string" && row.id && !(Array.isArray(row.task_kinds) && row.task_kinds.length))
    .map((row) => ({
      id: row.id as string,
      context: [row.max_model_len, row.context_length].find((n) => Number.isInteger(n) && n > 0),
      vision: row.vision === true,
    }))
  return { baseURL, apiKey, routes }
}

export default Plugin.define({
  id: "mlx-workbench",
  setup: async (ctx) => {
    let door = await frontDoor().catch(() => undefined)
    let previous = new Set<string>()

    await ctx.provider.transform((providers) => {
      if (!door) return
      providers.update(PROVIDER_ID, (provider) => {
        provider.activation = "enabled"
        provider.name = "MLX Workbench"
        provider.package = "aisdk:@ai-sdk/openai-compatible"
        provider.settings = { ...provider.settings, baseURL: door!.baseURL, apiKey: door!.apiKey, timeout: false }
      })
      const live = new Set(door.routes.map((route) => route.id))
      for (const id of previous) if (!live.has(id)) providers.models.remove(PROVIDER_ID, id)
      for (const route of door.routes) {
        providers.models.update(PROVIDER_ID, route.id, (model) => {
          model.name = route.id
          model.capabilities = {
            ...model.capabilities,
            tools: true,
            input: route.vision ? ["text", "image"] : ["text"],
            output: ["text"],
          }
          if (route.context) model.limit = { ...model.limit, context: route.context }
        })
      }
      previous = live
    })

    const reload = (ctx.provider as { reload?: () => Promise<void> }).reload
    if (typeof reload !== "function") return
    const timer = setInterval(async () => {
      const next = await frontDoor().catch(() => undefined)
      if (JSON.stringify(next) === JSON.stringify(door)) return
      door = next
      await reload.call(ctx.provider).catch(() => {})
    }, REFRESH_MS)
    return () => clearInterval(timer)
  },
})
