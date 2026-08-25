import React from "react";
import {
  Suggestion,
  SuggestionType,
} from "@figless/shared/internal";
import { localProtocol } from "@figless/shared/utils";
import { icons } from "../fig/icons";

type SuggestionIconProps = {
  suggestion: Suggestion;
  iconPath: string;
  style: React.CSSProperties;
};

/**
 * Normalise an icon URL.
 *
 * Upstream rewrote `fig://icon?type=x` to an https URL on Amazon's spec CDN.
 * figless serves the same icon set out of the app bundle, so the fig: form is
 * kept and resolved locally: drawing a suggestion list never causes a network
 * request. An unrecognised type falls back to the generic box glyph.
 *
 * The result stays a `fig:` URL so the template, colour and badge handling
 * below still applies; turning it into something a browser can fetch happens
 * in `assetSrc`, at the last moment.
 */
const transformIconUri = (icon: URL): URL => {
  if (icon.protocol !== "fig:") {
    return icon;
  }

  const host = icon.host === "" ? "path" : icon.host;

  if (icon.hostname === "icon") {
    const type = icon.searchParams.get("type");
    if (type && !icons.includes(type)) {
      return new URL("fig://icon?type=box");
    }
  }

  return new URL(`fig://${host}${icon.pathname}${icon.search}${icon.hash}`);
};

/**
 * The URL to actually load the image from.
 *
 * In the app that is the `fig:` URL itself, which the host serves. The browser
 * dev harness sets `assetBaseUrl` so the same icons come over http instead.
 */
const assetSrc = (icon: URL): string => {
  if (icon.protocol !== "fig:") {
    return icon.toString();
  }
  return localProtocol(icon.host, `${trimLeadingSlash(icon.pathname)}${icon.search}`);
};

const trimLeadingSlash = (value: string) =>
  value.startsWith("/") ? value.slice(1) : value;

function renderIcon(icon: URL, height: string | number) {
  const isFigProtocol = icon.protocol === "fig:";

  const isTemplate = isFigProtocol ? icon.host.endsWith("template") : false;

  const color = isFigProtocol ? icon.searchParams.get("color") : undefined;
  const badge = isFigProtocol ? icon.searchParams.get("badge") : undefined;
  const type = isFigProtocol ? icon.searchParams.get("type") : undefined;

  return (
    <div
      role="img"
      aria-label={
        type
          ? `Icon for ${type}`
          : isTemplate
            ? "Template icon"
            : `Icon for ${icon.pathname}`
      }
      className="grid overflow-hidden bg-contain bg-no-repeat"
      style={{
        height,
        width: height,
        minWidth: height,
        minHeight: height,
        fontSize: typeof height === "number" ? height * 0.6 : height,
        backgroundImage: isTemplate
          ? `url(${assetSrc(new URL(`fig://template?color=${color}`))})`
          : `url(${assetSrc(icon)})`,
      }}
    >
      {badge &&
        (isTemplate ? (
          <span
            className="place-self-center text-center text-white"
            style={{
              fontSize: typeof height === "number" ? height * 0.5 : height,
            }}
          >
            {badge}
          </span>
        ) : (
          <span
            className="flex h-2.5 w-2.5 place-content-center place-self-end bg-contain bg-no-repeat text-[80%] text-white"
            style={{
              backgroundImage: `url(${assetSrc(
                new URL(`fig://template?color=${color}`),
              )})`,
            }}
          >
            {badge}
          </span>
        ))}
    </div>
  );
}

const SuggestionIcon = ({
  suggestion,
  iconPath,
  style,
}: SuggestionIconProps) => {
  const { icon, name, type } = suggestion;
  let img;
  let { height } = style;

  // The icon is a Emoji or text if it is <4 length
  if (icon && icon.length < 4) {
    if (typeof height === "number") {
      height *= 0.8;
    }
    img = (
      <span
        style={{
          fontSize: height,
        }}
        className="relative right-[0.0625rem] pb-2.5"
      >
        {icon}
      </span>
    );
  }

  if (!img && icon && typeof icon === "string") {
    try {
      const iconUri = new URL(icon);
      img = renderIcon(transformIconUri(iconUri), height ?? 0);
    } catch (_err) {
      if (typeof height === "number") {
        height *= 0.8;
      }
      img = (
        <span
          style={{
            fontSize: height,
          }}
          className="relative right-[0.0625rem] pb-2.5"
        >
          {icon}
        </span>
      );
    }
  }

  if (!img) {
    const srcMap: Partial<Record<SuggestionType | "other", URL>> = {
      folder: new URL(`fig://path/${encodeURI(`${iconPath}${name}`)}`),
      file: new URL(`fig://path/${encodeURI(`${iconPath}${name}`)}`),
      subcommand: new URL("fig://icon?type=command"),
      option: new URL("fig://icon?type=option"),
      shortcut: new URL("fig://template?color=3498db&badge=💡"),
      "auto-execute": new URL("fig://icon?type=carrot"),
      arg: new URL("fig://icon?type=box"),
      mixin: new URL("fig://template?color=628dad&badge=➡️"),
    };

    const src =
      (type && srcMap[type] ? srcMap[type] : undefined) ??
      new URL("fig://icon?type=box");

    img = renderIcon(src, height ?? 0);
  }

  return <div style={style}>{img}</div>;
};

export default SuggestionIcon;
