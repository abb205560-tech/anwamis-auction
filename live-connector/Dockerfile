# Use Node's slim Alpine base; this service must run continuously (not as a serverless function).
FROM node:22-alpine
WORKDIR /app
COPY package*.json ./
# The repository currently has no package-lock.json, so npm ci would fail during Render's Docker build.
RUN npm install --omit=dev
COPY src ./src
ENV NODE_ENV=production
EXPOSE 8080
CMD ["npm", "start"]
