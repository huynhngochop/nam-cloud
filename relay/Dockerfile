FROM denoland/deno:2.1.4
WORKDIR /app
COPY main.ts .
RUN deno cache main.ts
USER deno
EXPOSE 8080
CMD ["run", "--allow-net", "--allow-env=PORT", "main.ts"]
