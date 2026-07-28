# The action layers its quality-gate entrypoint over the published scanner image.
# Pinned to the release the action version ships with; bumped per release.
FROM ghcr.io/rigoryn/rigoryn-scanner:0.3.0

COPY entrypoint.sh /entrypoint.sh

# Strip CR in case the build context came from a CRLF (Windows) checkout.
RUN sed -i 's/\r$//' /entrypoint.sh && chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
