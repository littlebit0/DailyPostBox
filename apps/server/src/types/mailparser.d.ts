declare module "mailparser" {
  export interface ParsedMail {
    text?: string;
    html?: string | false;
    attachments?: Array<{
      filename?: string;
      contentType: string;
      size: number;
      content: Buffer;
    }>;
  }

  export interface SimpleParserOptions {
    keepCidLinks?: boolean;
    maxHtmlLengthToParse?: number;
    skipHtmlToText?: boolean;
  }

  export function simpleParser(
    source: Buffer | string | NodeJS.ReadableStream,
    options?: SimpleParserOptions
  ): Promise<ParsedMail>;
}
