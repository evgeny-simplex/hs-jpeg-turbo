{-# LANGUAGE FlexibleContexts #-}
{-# LANGUAGE TypeFamilies #-}

module Reference
  ( JpegDecoder(..)
  , OutputKind(..)
  , referencePrepare
  ) where

import Codec.Picture (DynamicImage(..), Image(..), Pixel(..), PixelRGB8, PixelRGBA8(..), convertRGB8, convertRGBA8, dynamicMap, dynamicPixelMap, generateImage, pixelMap)
import Codec.Picture.JPEGTurbo (encodeRGB)
import Codec.Picture.Sandbox
import Codec.Picture.Spng qualified as Spng
import Control.Monad (guard, when, (<=<))
import Control.Monad.Trans.Class (lift)
import Control.Monad.Trans.Except (ExceptT(..), except, runExceptT)
import Data.ByteString (ByteString)
import Data.ByteString qualified as B
import Data.ByteString.Base64.Lazy qualified as LB64
import Data.ByteString.Lazy qualified as LB
import Data.ByteString.Unsafe qualified as BU
import Data.Int (Int32, Int64)
import Data.List (find, maximumBy, minimumBy, sortOn)
import Data.Maybe (fromMaybe, listToMaybe)
import Data.Ord (comparing)
import Data.Vector.Storable qualified as V
import Data.Vector.Storable.Mutable qualified as VM
import Data.Word (Word8)
import Foreign (Ptr, alloca, allocaBytes, castPtr, nullPtr, peek)
import Foreign.C.String (CString, peekCString)
import Foreign.C.Types (CFloat(..), CInt(..), CUChar, CULong(..))
import Foreign.Storable (Storable)
import GHC.Float (double2Float, float2Double, int2Double, int2Float)
import GHC.Float.RealFracMethods (floorDoubleInt)
import System.IO.Unsafe (unsafePerformIO)

data JpegDecoder = MasterJpegDecoder | SandboxDecoder
  deriving (Eq, Show)

data OutputKind = OutputBytes (Maybe ImageFormat) | OutputDataUri
  deriving (Eq, Show)

data ImageOutput = ImageBytes | ImageDataUri

data ColourProfile = CPNone | CPDisplayP3
  deriving (Eq)

referencePrepare :: JpegDecoder -> ByteString -> Limits -> Int -> PrepareBox -> Bool -> [(OutputKind, Int64)] -> ByteString -> IO (Either String [Either String LB.ByteString])
referencePrepare decoder displayP3 limits maxPixels box square outputs input = runExceptT do
  (header, img, Metadata {iccProfile, exif}) <-
    if decoder == MasterJpegDecoder && "\xFF\xD8" `B.isPrefixOf` input
      then masterJpeg
      else ExceptT $ decodeImage options input
  (_, size) <- except $ decodeSizes box header
  let oriented = orientImage (exifOrientation exif) $ resizeToSize box size img
      picture = if square then cropToSquare oriented else oriented
      profile = maybe CPNone (colourProfile displayP3) iccProfile
  lift $ mapM (\(kind, maxSize) -> fitOutput kind maxSize picture profile) outputs
  where
    options = DecodeOptions {limits, maxPixels, outputSize = fmap fst . decodeSizes box}
    masterJpeg = do
      (jpegWidth, jpegHeight) <- ExceptT $ readJpegSize input
      let header = ImageHeader {format = JPEG, width = jpegWidth, height = jpegHeight, frameCount = 1, loopCount = 1}
      (decodeSize, _) <- except $ decodeSizes box header
      img <- ExceptT $ decodeJpeg maxPixels (memoryLimitMB limits) decodeSize input
      let segments = jpegSegments $ B.drop 2 input
      pure (header, img, Metadata {iccProfile = jpegIccProfile segments, exif = exifTiff segments})
    fitOutput kind maxSize picture profile = case kind of
      OutputBytes format -> fitImage displayP3 ImageBytes (fromMaybe (imageFormat picture) format) maxSize picture profile
      OutputDataUri -> fitImage displayP3 ImageDataUri (imageFormat picture) maxSize picture profile

readJpegSize :: ByteString -> IO (Either String (Int, Int))
readJpegSize jpeg = withJpegHeader jpeg \w h _ -> pure $ Right (w, h)

decodeJpeg :: Int -> Int -> (Int, Int) -> ByteString -> IO (Either String DynamicImage)
decodeJpeg maxPixels maxMemoryMB (w, h) jpeg = withJpegHeader jpeg \_ _ channels -> do
  pixels <- VM.new (w * h * channels)
  failure <- BU.unsafeUseAsCStringLen jpeg \(buf, len) -> VM.unsafeWith pixels \p -> allocaBytes referenceErrorSize \err -> do
    status <- referenceJpegDecode (castPtr buf) (fromIntegral len) (fromIntegral maxPixels) (fromIntegral maxMemoryMB) (fromIntegral w) (fromIntegral h) p err
    if status == 0 then pure Nothing else Just <$> peekCString err
  samples <- V.unsafeFreeze pixels
  pure $ case (failure, channels) of
    (Just e, _) -> Left e
    (_, 1) -> Right $ ImageY8 $ Image w h samples
    (_, 4) -> Right $ ImageCMYK8 $ Image w h samples
    _ -> Right $ ImageRGB8 $ Image w h samples

withJpegHeader :: ByteString -> (Int -> Int -> Int -> IO (Either String a)) -> IO (Either String a)
withJpegHeader jpeg action = do
  header <- BU.unsafeUseAsCStringLen jpeg \(buf, len) -> alloca \w -> alloca \h -> alloca \c -> allocaBytes referenceErrorSize \err -> do
    status <- referenceJpegHeader (castPtr buf) (fromIntegral len) w h c err
    if status == 0
      then Right <$> ((,,) <$> (fromIntegral <$> peek w) <*> (fromIntegral <$> peek h) <*> (fromIntegral <$> peek c))
      else Left <$> peekCString err
  either (pure . Left) (\(w, h, channels) -> action w h channels) header

referenceErrorSize :: Int
referenceErrorSize = 200

foreign import ccall safe "reference_jpeg_header" referenceJpegHeader :: Ptr CUChar -> CULong -> Ptr CInt -> Ptr CInt -> Ptr CInt -> CString -> IO CInt

foreign import ccall safe "reference_jpeg_decode" referenceJpegDecode :: Ptr CUChar -> CULong -> CInt -> CInt -> CInt -> CInt -> Ptr Word8 -> CString -> IO CInt

jpegSegments :: ByteString -> [(Word8, ByteString)]
jpegSegments s
  | B.length s < 4 || B.index s 0 /= 0xFF || marker == 0xDA = []
  | otherwise = (marker, B.take (len - 2) $ B.drop 4 s) : jpegSegments (B.drop (2 + len) s)
  where
    marker = B.index s 1
    len = fromIntegral (B.index s 2) * 256 + fromIntegral (B.index s 3)

exifTiff :: [(Word8, ByteString)] -> Maybe ByteString
exifTiff segments = listToMaybe [B.drop 6 segment | (0xE1, segment) <- segments, "Exif\0\0" `B.isPrefixOf` segment]

jpegIccProfile :: [(Word8, ByteString)] -> Maybe ByteString
jpegIccProfile segments = do
  chunks <- sortOn (\(n, _, _) -> n) <$> mapM iccChunk iccSegments
  let profile = B.concat [chunk | (_, _, chunk) <- chunks]
  guard $ [n | (n, _, _) <- chunks] == [1 .. length chunks] && all (\(_, count, _) -> count == length chunks) chunks && not (B.null profile)
  pure profile
  where
    iccSegments = [segment | (0xE2, segment) <- segments, "ICC_PROFILE\0" `B.isPrefixOf` segment]
    iccChunk segment
      | B.length segment < 14 = Nothing
      | otherwise = Just (fromIntegral $ B.index segment 12, fromIntegral $ B.index segment 13, B.drop 14 segment)

imageFormat :: DynamicImage -> ImageFormat
imageFormat = \case
  ImageYA8 img -> alphaFormat 2 img
  ImageYA16 img -> alphaFormat 2 img
  ImageRGBA8 img -> alphaFormat 4 img
  ImageRGBA16 img -> alphaFormat 4 img
  _ -> JPEG
  where
    alphaFormat :: (Storable (PixelBaseComponent a), Eq (PixelBaseComponent a), Bounded (PixelBaseComponent a)) => Int -> Image a -> ImageFormat
    alphaFormat components Image {imageData}
      | opaqueFrom (components - 1) = JPEG
      | otherwise = PNG
      where
        opaqueFrom !i
          | i >= V.length imageData = True
          | V.unsafeIndex imageData i /= maxBound = False
          | otherwise = opaqueFrom (i + components)

decodeSizes :: PrepareBox -> ImageHeader -> Either String ((Int, Int), (Int, Int))
decodeSizes box ImageHeader {format, width, height} = case box of
  HalvedWithin maxSide -> case format of
    PNG -> Right ((width, height), (width, height))
    _ -> maybe imageDoesNotFit (\(halvings, size) -> Right (decoded (2 ^ min 3 halvings) size, size)) $ displaySizeWithin maxSide width height
  FittedWithin maxSide -> let cover = fittedSize (2 * maxSide) in Right (decoded (fittedScale cover) cover, fittedSize maxSide)
  where
    decoded scale size = case format of
      JPEG -> (dctScaled scale width, dctScaled scale height)
      _ -> size
    fittedSize maxSide
      | width <= maxSide && height <= maxSide = (width, height)
      | width >= height = (maxSide, max 1 $ floor (fromIntegral (height * maxSide) / fromIntegral width + 0.5 :: Double))
      | otherwise = (max 1 $ floor (fromIntegral (width * maxSide) / fromIntegral height + 0.5 :: Double), maxSide)
    fittedScale (w, h) = fromMaybe 1 $ find (\scale -> dctScaled scale width >= w && dctScaled scale height >= h) [8, 4, 2]

dctScaled :: Int -> Int -> Int
dctScaled scale side = (side + scale - 1) `div` scale

displaySize :: Int -> Int -> Maybe (Int, (Int, Int))
displaySize = displaySizeWithin maxDisplaySide

displaySizeWithin :: Int -> Int -> Int -> Maybe (Int, (Int, Int))
displaySizeWithin maxSide = go 0
  where
    go n w h
      | w <= maxSide && h <= maxSide = Just (n, (w, h))
      | w < 2 || h < 2 = Nothing
      | otherwise = go (n + 1) (scaledSide 2 w) (scaledSide 2 h)

resizeToSize :: PrepareBox -> (Int, Int) -> DynamicImage -> DynamicImage
resizeToSize box size@(w, h) img
  | dynamicMap (hasSize size) img = img
  | ImageRGBA8 rgba <- img = ImageRGBA8 $ stbirResize resizeFilter 4 3 0 w h rgba
  | otherwise = ImageRGB8 $ stbirResize resizeFilter 3 (-1) 0 w h $ convertRGB8 img
  where
    resizeFilter = case box of
      HalvedWithin _ -> 0
      FittedWithin _ -> 4

exifOrientation :: Maybe ByteString -> Int
exifOrientation exif = fromMaybe 1 $ listToMaybe [v | (0x0112, 3, Just v) <- maybe [] tiffEntries exif, v >= 1 && v <= 8]

tiffEntries :: ByteString -> [(Int, Int, Maybe Int)]
tiffEntries tiff = fromMaybe [] $ do
  order <- case B.take 2 tiff of
    "II" -> Just B.reverse
    "MM" -> Just id
    _ -> Nothing
  let field n i
        | i < 0 || B.length bytes /= n = Nothing
        | otherwise = Just $ B.foldl' (\a b -> a * 256 + fromIntegral b) 0 $ order bytes
        where
          bytes = B.take n $ B.drop i tiff
      u16 = field 2
  ifd <- field 4 4
  entries <- u16 ifd
  pure
    [ (tag, kind, value)
      | e <- [ifd + 2 + 12 * k | k <- [0 .. entries - 1]],
        Just tag <- [u16 e],
        Just kind <- [u16 (e + 2)],
        let value = case kind of
              3 -> u16 (e + 8)
              4 -> field 4 (e + 8)
              _ -> Nothing
    ]

orientImage :: Int -> DynamicImage -> DynamicImage
orientImage orientation = dynamicPixelMap (orientPixels orientation)

orientPixels :: Pixel a => Int -> Image a -> Image a
orientPixels orientation img@Image {imageWidth = w, imageHeight = h} = case orientation of
  2 -> generateImage (\x y -> pixelAt img (w - 1 - x) y) w h
  3 -> generateImage (\x y -> pixelAt img (w - 1 - x) (h - 1 - y)) w h
  4 -> generateImage (\x y -> pixelAt img x (h - 1 - y)) w h
  5 -> generateImage (\x y -> pixelAt img y x) h w
  6 -> generateImage (\x y -> pixelAt img y (h - 1 - x)) h w
  7 -> generateImage (\x y -> pixelAt img (w - 1 - y) (h - 1 - x)) h w
  8 -> generateImage (\x y -> pixelAt img (w - 1 - y) x) h w
  _ -> img

cropToSquare :: DynamicImage -> DynamicImage
cropToSquare = dynamicPixelMap crop
  where
    crop :: Pixel a => Image a -> Image a
    crop img@Image {imageWidth = w, imageHeight = h, imageData}
      | w == h = img
      | otherwise = Image side side $ V.concat [V.slice ((y * w + x0) * n) (side * n) imageData | y <- [y0 .. y0 + side - 1]]
      where
        side = min w h
        n = V.length imageData `div` (w * h)
        x0 = (w - side) `div` 2
        y0 = (h - side) `div` 2

colourProfile :: ByteString -> ByteString -> ColourProfile
colourProfile displayP3 profile = fromMaybe CPNone $ do
  primaries <- iccPrimaries profile
  p3Primaries <- iccPrimaries displayP3
  CPDisplayP3 <$ guard (and $ zipWith (\v v' -> abs (v - v') <= 2) primaries p3Primaries)

iccPrimaries :: ByteString -> Maybe [Integer]
iccPrimaries profile = do
  guard $ slice 16 4 == Just "RGB " && slice 20 4 == Just "XYZ "
  count <- unsigned <$> slice 128 4
  table <- slice 132 (12 * count)
  concat <$> mapM (colorant <=< tagEntry table) ["rXYZ", "gXYZ", "bXYZ"]
  where
    tagEntry entries sig
      | B.null entries = Nothing
      | B.take 4 entries == sig = Just $ B.take 12 entries
      | otherwise = tagEntry (B.drop 12 entries) sig
    colorant entry = do
      let offset = unsigned $ B.take 4 $ B.drop 4 entry
          size = unsigned $ B.drop 8 entry
      guard $ size >= 20
      tag <- slice offset size
      guard $ "XYZ " `B.isPrefixOf` tag
      pure [s15Fixed16 $ B.take 4 $ B.drop i tag | i <- [8, 12, 16]]
    slice i n
      | i + n > toInteger (B.length profile) = Nothing
      | otherwise = Just $ B.take (fromInteger n) $ B.drop (fromInteger i) profile
    unsigned = B.foldl' (\a b -> a * 256 + toInteger b) 0
    s15Fixed16 = toInteger . (fromInteger :: Integer -> Int32) . unsigned

fitImage :: ByteString -> ImageOutput -> ImageFormat -> Int64 -> DynamicImage -> ColourProfile -> IO (Either String LB.ByteString)
fitImage displayP3 output format maxSize img profile
  | dynamicMap (hasSideAbove maxImageSide) img = pure imageDoesNotFit
  | otherwise = maybe (pure imageDoesNotFit) (fitLargest . snd) $ dynamicMap (\i -> displaySize (imageWidth i) (imageHeight i)) img
  where
    (out, quality, jpegBitsPerPixel, pngBitsPerPixel, dataBytes, outputLength) = case output of
      ImageBytes -> (id, 65, 0.9, Nothing, id, id)
      ImageDataUri -> (toDataUri format, 20, 0.35, Just 8, \target -> 0.75 * max 0 (target - fromIntegral (LB.length $ toDataUri format "")), \n -> 4 * ((n + 2) `div` 3))
    pixelsFor bitsPerPixel target = 8 * dataBytes target / bitsPerPixel
    keptProfile = displayP3 <$ guard (profile == CPDisplayP3 && fromIntegral (outputLength $ B.length displayP3) <= maxSize `div` 10)
    fitLargest largest = case format of
      PNG -> do
        let png = fmap (out . LB.fromStrict) . encodeSmallerPng keptProfile
        fmap snd <$> fitSize maxSize (pixelsFor <$> pngBitsPerPixel) largest (png . scaleRGBA8 (convertRGBA8 img))
      _ -> do
        let rgb = convertRGB8 img
            largestRGB = scaleRGB8 rgb largest
            scale size = if size == largest then largestRGB else scaleRGB8 rgb size
            jpeg q = fmap (out . LB.fromStrict) . encodeRGB q keptProfile
        fitSize maxSize (Just $ pixelsFor jpegBitsPerPixel) largest (jpeg quality . scale) >>= \case
          Right (size, r) | size == largest && fromIntegral (LB.length r) < minFill * fromIntegral maxSize -> Right <$> bisect maxSize (`jpeg` largestRGB) (quality, r) 96
          r -> pure $ snd <$> r

fitSize :: Int64 -> Maybe (Double -> Double) -> (Int, Int) -> ((Int, Int) -> IO LB.ByteString) -> IO (Either String ((Int, Int), LB.ByteString))
fitSize maxSize firstPixels (lw, lh) encode = search [] $ maybe lw (widthFor . ($ target)) firstPixels
  where
    search tried w = do
      r <- encode $ sizeOf w
      let tried' = (w, r) : tried
      if fits r && (size r >= minFill * limit || w == lw)
        then pure $ Right (sizeOf w, r)
        else maybe (largestFit tried') (search tried') $ nextWidth tried' w r
    nextWidth tried w r
      | length tried >= 8 = Nothing
      | predicted `notElem` map fst tried = Just predicted
      | hi - lo > 1 = Just $ (lo + hi) `div` 2
      | otherwise = Nothing
      where
        predicted = widthFor $ pixels w * (target / size r) ** (1 / slope tried)
        lo = maximum $ 0 : map fst (filter (fits . snd) tried)
        hi = minimum $ lw + 1 : [x | (x, r') <- tried, not (fits r'), x > lo]
    slope ((w2, r2) : (w1, r1) : _)
      | w1 /= w2 && size r1 /= size r2 && a >= 0.4 && a <= 1.3 = a
      where
        a = log (size r2 / size r1) / log (pixels w2 / pixels w1)
    slope _ = 0.85
    largestFit tried = case filter (fits . snd) tried of
      [] -> shrink $ minimum $ map fst tried
      fitting -> let (w, r) = maximumBy (comparing fst) fitting in pure $ Right (sizeOf w, r)
    shrink w
      | w < 2 = pure imageDoesNotFit
      | otherwise = do
          let w' = w `div` 2
          r <- encode $ sizeOf w'
          if fits r then pure $ Right (sizeOf w', r) else shrink w'
    widthFor p = max 1 $ min lw $ round $ sqrt (p * fromIntegral lw / fromIntegral lh)
    sizeOf w = (w, max 1 $ floor (fromIntegral (w * lh) / fromIntegral lw + 0.5 :: Double))
    pixels w = let (w', h') = sizeOf w in fromIntegral (w' * h')
    fits r = LB.length r <= maxSize
    size = fromIntegral . LB.length
    limit = fromIntegral maxSize
    target = sqrt minFill * limit

minFill :: Double
minFill = 0.97

imageDoesNotFit :: Either String a
imageDoesNotFit = Left "image does not fit"

bisect :: Int64 -> (Int -> IO LB.ByteString) -> (Int, LB.ByteString) -> Int -> IO LB.ByteString
bisect maxSize encode = go
  where
    go (good, r) bad
      | bad - good <= 1 = pure r
      | otherwise = do
          let m = (good + bad) `div` 2
          r' <- encode m
          case compare (LB.length r') maxSize of
            LT -> go (m, r') bad
            EQ -> pure r'
            GT -> go (good, r) m

encodeSmallerPng :: Maybe ByteString -> Image PixelRGBA8 -> IO ByteString
encodeSmallerPng profile img = minimumBy (comparing B.length) <$> mapM encode [False, True]
  where
    encode filtering = either fail pure =<< Spng.encodePng (Spng.EncodeOptions 9 filtering profile) img

maxImageSide :: Int
maxImageSide = 16384

maxDisplaySide :: Int
maxDisplaySide = 4320

hasSideAbove :: Int -> Image a -> Bool
hasSideAbove side img = imageWidth img > side || imageHeight img > side

hasSize :: (Int, Int) -> Image a -> Bool
hasSize (w, h) img = imageWidth img == w && imageHeight img == h

scaleRGB8 :: Image PixelRGB8 -> (Int, Int) -> Image PixelRGB8
scaleRGB8 img size
  | hasSize size img = img
  | otherwise = scaled {imageData = sharpen 3 size $ imageData scaled}
  where
    scaled = catmullRom 3 (-1) 0 size img

scaleRGBA8 :: Image PixelRGBA8 -> (Int, Int) -> Image PixelRGBA8
scaleRGBA8 img = scale
  where
    premultiplied = pixelMap premultiply img
    scale size
      | hasSize size img = img
      | otherwise = pixelMap unpremultiply $ scaled {imageData = sharpen 4 size $ imageData scaled}
      where
        scaled = catmullRom 4 3 1 size premultiplied

catmullRom :: (Pixel a, PixelBaseComponent a ~ Word8) => Int -> Int -> Int -> (Int, Int) -> Image a -> Image a
catmullRom components alpha flags (w, h) = stbirResize 4 components alpha flags w h

stbirResize :: (Pixel a, PixelBaseComponent a ~ Word8) => Int -> Int -> Int -> Int -> Int -> Int -> Image a -> Image a
stbirResize resizeFilter components alpha flags w' h' Image {imageWidth, imageHeight, imageData} = unsafePerformIO do
  output <- VM.new (w' * h' * components)
  rc <- V.unsafeWith imageData \input -> VM.unsafeWith output \p ->
    stbirResizeRegion input (fromIntegral imageWidth) (fromIntegral imageHeight) 0 p (fromIntegral w') (fromIntegral h') 0 0 (fromIntegral components)
      (fromIntegral alpha) (fromIntegral flags) 1 1 (fromIntegral resizeFilter) (fromIntegral resizeFilter) 0 nullPtr 0 0 1 1
  when (rc == 0) $ fail "stbir_resize_region failed"
  Image w' h' <$> V.unsafeFreeze output

foreign import ccall unsafe "stbir_resize_region" stbirResizeRegion
  :: Ptr Word8 -> CInt -> CInt -> CInt -> Ptr Word8 -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt -> CInt
  -> Ptr () -> CFloat -> CFloat -> CFloat -> CFloat -> IO CInt

premultiply :: PixelRGBA8 -> PixelRGBA8
premultiply (PixelRGBA8 r g b a) = PixelRGBA8 (multiply r) (multiply g) (multiply b) a
  where
    multiply c = fromIntegral ((fromIntegral c * fromIntegral a + 127) `div` 255 :: Int)

unpremultiply :: PixelRGBA8 -> PixelRGBA8
unpremultiply (PixelRGBA8 r g b a) = PixelRGBA8 (divide r) (divide g) (divide b) a
  where
    divide c
      | a == 0 = 0
      | otherwise = fromIntegral (min 255 $ (fromIntegral c * 255 + fromIntegral a `div` 2) `div` fromIntegral a :: Int)

sharpen :: Int -> (Int, Int) -> V.Vector Word8 -> V.Vector Word8
sharpen channels (w, h) samples = V.create do
  rows <- VM.unsafeNew $ sharpenTaps * stride
  out <- VM.unsafeNew $ V.length samples
  let blurRows !r
        | r == min h sharpenRadius = pure ()
        | otherwise = blurRow r >> blurRows (r + 1)
      blurRow !r = blurPixels 0
        where
          blurPixels !p
            | p == w = pure ()
            | otherwise = blurSamples 0
            where
              tap t = (r * w + clampIndex w (p + t)) * channels
              !i0 = tap (-2)
              !i1 = tap (-1)
              !i2 = tap 0
              !i3 = tap 1
              !i4 = tap 2
              blurSamples !c
                | c == channels = blurPixels (p + 1)
                | otherwise = do
                    let sample i = int2Double $ fromEnum $ V.unsafeIndex samples $ i + c
                    VM.unsafeWrite rows (rowStart r + p * channels + c) $ double2Float $ convolve (sample i0) (sample i1) (sample i2) (sample i3) (sample i4)
                    blurSamples (c + 1)
      sharpenRows !y
        | y == h = pure ()
        | otherwise = do
            when (y + sharpenRadius < h) $ blurRow $ y + sharpenRadius
            sharpenSamples 0
        where
          row t = rowStart $ clampIndex h $ y + t
          !r0 = row (-2)
          !r1 = row (-1)
          !r2 = row 0
          !r3 = row 1
          !r4 = row 2
          sharpenSamples !x
            | x == stride = sharpenRows (y + 1)
            | otherwise = do
                let blurred r = float2Double <$> VM.unsafeRead rows (r + x)
                b <- convolve <$> blurred r0 <*> blurred r1 <*> blurred r2 <*> blurred r3 <*> blurred r4
                let i = y * stride + x
                VM.unsafeWrite out i $ unsharp (V.unsafeIndex samples i) $ double2Float b
                sharpenSamples (x + 1)
  blurRows 0
  sharpenRows 0
  pure out
  where
    stride = channels * w
    rowStart r = (r `mod` sharpenTaps) * stride
    convolve a b c d e = k0 * a + k1 * b + k2 * c + k3 * d + k4 * e
    (k0, k1, k2, k3, k4) = sharpenKernel
    unsharp v b = toEnum $ max 0 $ min 255 $ floorDoubleInt (int2Double n + sharpenAmount * float2Double (int2Float n - b) + 0.5)
      where
        n = fromEnum v

clampIndex :: Int -> Int -> Int
clampIndex n i = max 0 $ min (n - 1) i

sharpenKernel :: (Double, Double, Double, Double, Double)
sharpenKernel = case V.toList sharpenWeights of
  [k0, k1, k2, k3, k4] -> (k0, k1, k2, k3, k4)
  weights -> error $ "sharpenKernel: 5 taps expected, " <> show (length weights) <> " computed"

sharpenTaps :: Int
sharpenTaps = V.length sharpenOffsets

sharpenOffsets :: V.Vector Int
sharpenOffsets = V.enumFromTo (-radius) radius
  where
    radius = ceiling (3 * sharpenSigma)

sharpenWeights :: V.Vector Double
sharpenWeights = V.map (/ V.sum weights) weights
  where
    weights = V.map (\t -> let d = fromIntegral t in exp (negate d * d / (2 * sharpenSigma * sharpenSigma))) sharpenOffsets

sharpenRadius :: Int
sharpenRadius = V.last sharpenOffsets

sharpenAmount :: Double
sharpenAmount = 0.5

sharpenSigma :: Double
sharpenSigma = 0.6

scaledSide :: Float -> Int -> Int
scaledSide scale side = round $ fromIntegral side / scale

toDataUri :: ImageFormat -> LB.ByteString -> LB.ByteString
toDataUri format body = "data:image/" <> mime <> ";base64," <> LB64.encode body
  where
    mime = case format of
      PNG -> "png"
      _ -> "jpg"
