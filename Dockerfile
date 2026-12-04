FROM dart:stable AS build

WORKDIR /app
COPY server.dart ./
RUN dart compile exe server.dart -o /app/server

FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    chromium \
    fonts-liberation \
    fonts-noto-color-emoji \
    libnss3 \
    libxss1 \
    libasound2 \
    libatk-bridge2.0-0 \
    libgtk-3-0 \
    libgbm1 \
    && rm -rf /var/lib/apt/lists/*

ENV CHROME_BIN=/usr/bin/chromium
ENV PORT=3000

WORKDIR /app
COPY --from=build /app/server /app/server
COPY public/ /app/public/

RUN mkdir -p /app/data /app/.tiktok_session

EXPOSE 3000
CMD ["/app/server"]
