import { memo, useMemo, useRef } from "react"
import { ToolCard } from "./ToolCard"
import { RawHTML } from "./RawHTML"
import { MarkdownContent } from "../markdown/MarkdownContent"
import { highlightHtmlCode } from "../markdown/highlightHtmlCode"
import { markdownCodeBlock } from "../markdown/markdownCodeBlock"
import { exclamationCircleFill, filePdfFill } from "../utils/icons"
import { useFullscreen } from "./useFullscreen"
import { useChatStopScroll } from "./context"

interface ContentExtraItem {
  type: "image" | "pdf" | "text"
  src?: string
  filename?: string
  value?: string
  value_type?: "html" | "markdown" | "text" | "code"
}

function PdfBadge({ filename }: { filename: string }) {
  return (
    <div className="shiny-chat-pdf badge fs-6 text-bg-secondary">
      <span
        className="shiny-chat-pdf__icon me-1"
        dangerouslySetInnerHTML={{ __html: filePdfFill }}
      />
      <span className="shiny-chat-pdf__filename font-monospace">
        {filename}
      </span>
    </div>
  )
}

function ContentExtraText({
  value,
  valueType,
}: {
  value: string
  valueType: string
}) {
  if (valueType === "html") {
    return <RawHTML html={value} />
  } else if (valueType === "text") {
    return <p>{value}</p>
  } else if (valueType === "markdown") {
    // Text parts auto-converted from tool output (e.g. an MCP result that
    // mixes text and images) are third-party data: keep the untrusted default.
    return (
      <MarkdownContent
        content={value}
        contentType="markdown"
        streaming={false}
      />
    )
  }
  return (
    <MarkdownContent
      content={markdownCodeBlock(value, "text")}
      contentType="markdown"
      streaming={false}
    />
  )
}

export interface ToolResultProps {
  toolName: string
  toolTitle?: string
  label?: string
  intent?: string
  status: string
  value: string
  valueType: string
  requestCall?: string
  showRequest?: boolean
  fullScreen?: boolean
  initialExpanded?: boolean
  icon?: string
  footer?: string
}

export const ToolResult = memo(function ToolResult({
  toolName,
  toolTitle,
  label,
  intent,
  status,
  value,
  valueType,
  requestCall,
  showRequest = false,
  fullScreen = false,
  initialExpanded = false,
  icon: iconProp,
  footer,
}: ToolResultProps) {
  const cardRef = useRef<HTMLDivElement>(null)
  const { enterFullscreen, overlay } = useFullscreen(cardRef)
  const stopScroll = useChatStopScroll()

  const isError = status === "error"
  const classStatus = isError ? "text-danger" : ""
  const icon = isError ? exclamationCircleFill : iconProp

  return (
    <>
      <ToolCard
        toolName={toolName}
        toolTitle={toolTitle}
        label={label}
        intent={intent}
        icon={icon}
        classStatus={classStatus}
        statusNote={isError ? "failed" : undefined}
        fullScreen={fullScreen}
        initialExpanded={initialExpanded}
        footer={footer}
        onEnterFullscreen={enterFullscreen}
        cardRef={cardRef}
        // Body errors can derive from any of these inputs. The boundary must
        // retry when any of them changes, not just the result value.
        resetKey={`${valueType}${showRequest}${requestCall}${value}`}
      >
        {/* A component (not an inline call) so a malformed requestCall throws
            below ToolCard's body boundary and the card header survives. */}
        <ToolRequestDetails
          requestCall={requestCall}
          showRequest={showRequest}
          stopScroll={stopScroll}
        />
        <ToolResultValue
          value={value}
          valueType={valueType}
          showRequest={showRequest}
        />
      </ToolCard>
      {overlay}
    </>
  )
})

function ToolRequestDetails({
  requestCall,
  showRequest,
  stopScroll,
}: {
  requestCall: string | undefined
  showRequest: boolean
  stopScroll: ReturnType<typeof useChatStopScroll>
}): React.ReactNode {
  if (!showRequest || !requestCall) {
    return null
  }

  const requestMarkdown = markdownCodeBlock(requestCall, "")
  const isLongRequest = requestCall.split("\n").length > 2

  return (
    <div className="shiny-tool-result__request">
      {isLongRequest ? (
        <details onToggle={() => stopScroll?.()}>
          <summary>Tool call</summary>
          <MarkdownContent
            content={requestMarkdown}
            contentType="markdown"
            streaming={false}
          />
        </details>
      ) : (
        <>
          <strong>Tool call</strong>
          <MarkdownContent
            content={requestMarkdown}
            contentType="markdown"
            streaming={false}
          />
        </>
      )}
    </div>
  )
}

/**
 * The Tier-3 value: maps `value`/`valueType` to rendered content. Exported so
 * `ToolGroup` can reuse the exact same path for a migrated custom-display
 * payload — that path is `valueType === "html"` with `showRequest` false,
 * which is already the one case below that returns with no card chrome.
 */
export function ToolResultValue({
  value,
  valueType,
  showRequest,
}: {
  value: string
  valueType: string
  showRequest: boolean
}): React.ReactNode {
  const displayValue = value || "[Empty result]"

  // HTML values can embed multi-MB base64 images; keep the parse/highlight
  // round-trip out of unrelated re-renders.
  const highlightedHtml = useMemo(
    () =>
      valueType === "html" ? highlightHtmlCode(displayValue) : displayValue,
    [valueType, displayValue],
  )

  let resultContent: React.ReactNode

  if (valueType === "html") {
    resultContent = <RawHTML html={highlightedHtml} />
  } else if (valueType === "text") {
    resultContent = <p>{displayValue}</p>
  } else if (valueType === "content_extra") {
    try {
      const items = JSON.parse(value) as ContentExtraItem[]
      resultContent = (
        <div className="shiny-chat-content-extra">
          {items.map((item, i) => {
            if (item.type === "image") {
              return (
                <img key={i} src={item.src} className="shiny-chat-tool-image" />
              )
            } else if (item.type === "pdf") {
              return <PdfBadge key={i} filename={item.filename ?? ""} />
            } else if (item.type === "text") {
              return (
                <ContentExtraText
                  key={i}
                  value={item.value ?? ""}
                  valueType={item.value_type ?? "code"}
                />
              )
            }
            return null
          })}
        </div>
      )
    } catch {
      resultContent = (
        <MarkdownContent
          content={markdownCodeBlock(displayValue, "text")}
          contentType="markdown"
          streaming={false}
        />
      )
    }
  } else {
    const markdownContent =
      valueType !== "markdown"
        ? markdownCodeBlock(displayValue, "text")
        : displayValue

    resultContent = (
      <MarkdownContent
        content={markdownContent}
        contentType="markdown"
        // Developer-authored display markdown is trusted, like display.html.
        trusted={valueType === "markdown"}
        streaming={false}
      />
    )
  }

  if (!showRequest && valueType === "html") {
    return resultContent
  }

  const resultHeader = showRequest ? <strong>Tool result</strong> : null

  return (
    <div className="shiny-tool-result__result">
      {resultHeader}
      {resultContent}
    </div>
  )
}
