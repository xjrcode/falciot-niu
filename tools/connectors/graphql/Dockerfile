FROM python:3.12-slim-bookworm
RUN pip install --no-cache-dir graphql-core==3.2.5 && useradd --create-home --uid 10001 niu
WORKDIR /home/niu
COPY server.py ./
USER niu
EXPOSE 8080
CMD ["python", "server.py"]
