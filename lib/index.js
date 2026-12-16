import { execFile } from "node:child_process"
import fs from "node:fs"
import os from "node:os"
import path from "node:path"
import { fileURLToPath } from "node:url"
import { defineTool } from "@deepseek-ai/dsh-tools"

export const name = "dsh-doubao-cli"
export const inject = ["tools"]

const PLUGIN_ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
/** doubao.ps1 随插件一起分发；可用环境变量覆盖为自己的脚本路径 */
const SCRIPT_PATH = process.env.DSH_DOUBAO_SCRIPT || path.join(PLUGIN_ROOT, "scripts", "doubao.ps1")

function resolvePwsh() {
  const candidates = [
    process.env.DSH_PWSH,
    process.env.LOCALAPPDATA && path.join(process.env.LOCALAPPDATA, "Microsoft", "WindowsApps", "pwsh.exe"),
    process.env.ProgramFiles && path.join(process.env.ProgramFiles, "PowerShell", "7", "pwsh.exe"),
    "C:\\Program Files\\PowerShell\\7\\pwsh.exe",
  ].filter(Boolean)
  for (const candidate of candidates) {
    try {
      if (fs.existsSync(candidate)) return candidate
    } catch {
      /* 继续试下一个 */
    }
  }
  return "pwsh"
}

const PWSH = resolvePwsh()

const TEXT_OUTPUT = {
  schema: { type: "string" },
  render: (_args, value) => [{ type: "text", text: String(value) }],
}

/** 跑 doubao.ps1 的一个子命令；文字通过临时文件传入，避免命令行引号/长度问题 */
function runDoubao(args, timeoutMs, signal) {
  return new Promise((resolve) => {
    execFile(
      PWSH,
      ["-NoProfile", "-ExecutionPolicy", "Bypass", "-File", SCRIPT_PATH, ...args],
      { timeout: timeoutMs, maxBuffer: 32 * 1024 * 1024, windowsHide: true, encoding: "utf8", signal },
      (err, stdout, stderr) => {
        resolve({
          code: err && typeof err.code === "number" ? err.code : err ? 1 : 0,
          stdout: String(stdout ?? ""),
          stderr: String(stderr ?? ""),
          error: err ? String(err.message || err) : "",
        })
      },
    )
  })
}

/** 从输出里抠最后一个 JSON 行（进度日志在前面） */
function extractJson(text) {
  const lines = text.split(/\r?\n/).filter((l) => l.trim())
  for (let i = lines.length - 1; i >= 0; i--) {
    const line = lines[i].trim()
    if (line.startsWith("{") && line.endsWith("}")) {
      try {
        return JSON.parse(line)
      } catch {
        /* 继续往上找 */
      }
    }
  }
  return null
}

/** 去掉复制时带上来的界面按钮文字 */
const UI_TAILS = ["转为文档编辑", "在新对话中继续", "收藏", "追问", "反馈与举报", "删除"]

function cleanReply(s, prompt) {
  let out = String(s ?? "")
  // 全选复制会把整个会话都带上：从“我发的那句话”最后一次出现之后开始取
  if (prompt) {
    const p = prompt.slice(0, 40)
    const last = out.lastIndexOf(p)
    if (last >= 0) out = out.slice(last + p.length)
  }
  for (const tail of UI_TAILS) {
    const i = out.indexOf(tail)
    if (i >= 0) out = out.slice(0, i)
  }
  // 去掉残留的回显（如“展开全部”）
  out = out.replace(/^\s*展开全部\s*/, "")
  return out.replace(/\n{3,}/g, "\n\n").trim()
}

export function apply(ctx) {
  ctx.tools.register(
    defineTool({
      name: "doubao_task",
      description:
        "把一项任务交给本机的豆包工作版客户端去做，等它做完，把回复文字拿回来。适合写文案、查资料、让它出大纲、让它执行自己的技能。注意：会真的把消息发到豆包当前打开的会话，并占用前台键鼠约 1-3 分钟；回复太长时只能读到界面上渲染出来的部分。",
      parameters: {
        prompt: {
          type: "string",
          required: true,
          description: "要交给豆包的任务，一次说完，别指望它追问。",
        },
        timeout: { type: "number", description: "最多等多少秒，默认 180；长任务给 300-600。" },
        newSession: { type: "boolean", description: "发之前先新建一个会话，默认 false。" },
      },
      output: TEXT_OUTPUT,
      execute: async ({ prompt, timeout = 180, newSession = false }, exec) => {
        const signal = exec?.signal
        const wait = Math.max(30, Math.min(1800, Number(timeout) || 180))
        if (newSession) {
          await runDoubao(["new"], 90000, signal)
          await new Promise((r) => setTimeout(r, 2000))
        }
        const promptFile = path.join(
          os.tmpdir(),
          `dsh-doubao-${process.pid}-${Date.now()}-${Math.random().toString(36).slice(2, 8)}.txt`,
        )
        fs.writeFileSync(promptFile, String(prompt), "utf8")
        try {
          const { code, stdout, stderr, error } = await runDoubao(
            ["ask", "-File", promptFile, "-Json", "-Wait", String(wait)],
            (wait + 60) * 1000,
            signal,
          )
          const parsed = extractJson(stdout)
          if (parsed && parsed.ok) {
            return JSON.stringify({
              ok: true,
              settled: parsed.settled,
              elapsed: parsed.elapsed,
              reply: cleanReply(parsed.reply, prompt),
            })
          }
          return JSON.stringify({
            ok: false,
            exitCode: code,
            error: error || "豆包没有返回可解析的结果",
            stdoutTail: stdout.slice(-800),
            stderrTail: stderr.slice(-400),
          })
        } finally {
          try {
            fs.unlinkSync(promptFile)
          } catch {
            /* 临时文件删不掉不影响结果 */
          }
        }
      },
    }),
  )

  ctx.tools.register(
    defineTool({
      name: "doubao_status",
      description: "看豆包客户端在不在运行、窗口在哪。调用 doubao_task 之前先确认。",
      parameters: {},
      output: TEXT_OUTPUT,
      execute: async (_args, exec) => {
        const { stdout, stderr, error } = await runDoubao(["status"], 60000, exec?.signal)
        return (stdout.trim() || stderr.trim() || error || "没有输出").trim()
      },
    }),
  )

  ctx.tools.register(
    defineTool({
      name: "doubao_start",
      description: "把豆包客户端启动起来（已在运行就切前台）。",
      parameters: {},
      output: TEXT_OUTPUT,
      execute: async (_args, exec) => {
        const { stdout, stderr, error } = await runDoubao(["start"], 90000, exec?.signal)
        return (stdout.trim() || stderr.trim() || error || "已执行").trim()
      },
    }),
  )
}